%% The Session's one gossip pattern (PLAN 4b; DESIGN "promises and
%% observations"). One process per Session scope owns every record this
%% Device knows; it does not know what any of them means.
%%
%% A record is {author, subject, topic, value, revision}, signed by its
%% author. A promise is what a Device says about itself (author = subject); an
%% observation is what it sees of another Device or of the Session. The
%% newest revision per {author, subject, topic} is kept; a revision is its
%% author's Session time in milliseconds (UTC), strictly increasing. Promises
%% stay in force however old; observations live for their topic's lifetime.
%%
%% A river record goes over UDP to each connected neighbour; a receiver keeps
%% the newest revision. A neighbour that sends a record already held is pruned
%% (swarm_gossip_tree): that author's later records reach it as a fingerprint,
%% and it asks for the record if none arrives in time. What stays eager is each
%% author's first-arrival tree. Periodic digests repair missed durable records. When a new path connects, each side sends the
%% live river records and its own retained neighbour records. Device facts
%% and playback status stay on that link. Departure is a one-shot notice.
%%
%% Requests and answers are records too: a Device wishes for a privilege or a
%% Session setting, a grant holder answers about that Device, a ban names the
%% Device asked to leave. Everyone keeps them, so every Device shows the same
%% state; only the Device a record is about acts on it. Nobody waits for a
%% reply (DESIGN "one way").
%%
%% Neighbour searches spread with a small hop budget. Callbacks are addressed.
%%
%% swarm_gossip remains the caller API and registered role. This process owns
%% both general records and private return routes for incoming peer reads.
%%   swarm_read_routes       first hop and expiry per incoming read
%%   swarm_gossip_record        the record rules; signs and checks (who said it)
%%   swarm_gossip_seal          seals messages for the Session (who may read it)
%%   swarm_gossip_table         the records held; reads from any process
%%   swarm_gossip_receive    what arrives: opened, checked, kept, handed on
%%   swarm_gossip_river         forwards and repairs the records everyone keeps
%%   swarm_gossip_send       to one Device, all neighbours, a relay, Reception
%%   swarm_gossip_introduction  neighbour searches, a few hops out
%%   swarm_gossip_promises      kept promises: not kept, renewed, lapsed
%%   swarm_gossip_store         own records saved to disk and put back
%%   swarm_gossip_heard         counters, and when each Device was last heard
%%   swarm_gossip_events        each accepted record to the part that owns it
-module(swarm_gossip_server).
-behaviour(gen_server).
-export([send_neighbour/4,init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
-define(GREET_MS,2000).

graph_state() ->
    #{relayed => lists:sort([P || {P,#{state := connected,route := server}} <- maps:to_list(swarm_gossip_heard:connections())]),
      transport => swarm_gossip_heard:transport_stats(),kinds => swarm_gossip_heard:kind_stats()}.

init([]) ->
    %% At a Session's orderly end (End, Leave, quit) the supervisor's stop
    %% then queues behind promises already made, such as the audio receiver's
    %% off air: they are signed and sent before this process stops.
    process_flag(trap_exit,true),
    swarm_published_state:open(swarm_gossip_graph_state),
    erlang:send_after(rand:uniform(10000),self(),repair),
    swarm_load:schedule(),
    erlang:send_after(1000,self(),publish_counters),
    Table=swarm_session_scope:new_table(swarm_gossip,[named_table,protected,set,{read_concurrency,true}]),
    ets:insert(Table,{transport_started_ms,utc()}),
    swarm_published_state:publish(swarm_gossip_graph_state,graph_state()),
    {Pub,Private}=swarm_authentication:identity(),
    S=#{id => binary:encode_hex(Pub),private => Private,context => undefined,peers => [],records => #{},read_routes => undefined,
        pending => #{},heard => #{},introductions => #{},neighbour_records => #{},banned => #{},river_packets => #{},river_fp => #{},greeting => #{},tree => swarm_gossip_tree:new(),outbox => #{},waiting => #{},
        started => utc(),rejected => 0},
    %% Started after membership: an authorized Session gives its view now, so
    %% this Device's own records are back before the Session start returns.
    %% Promises membership made while gossip was not running yet are made
    %% again on gossip_started.
    gen_server:cast(swarm_session_scope:ref(swarm_session),gossip_started),
    case swarm_session:current() of
        {ok,View} -> {noreply,Ready}=handle_cast_now({view,View},S),{ok,Ready};
        _ -> {ok,S}
    end.

%% A record that must leave before this Device's Session stops (its own
%% departure): signed and sent before the caller goes on.
handle_call({make,Subject,Topic,Value},_,#{context := C}=S) when C=/=undefined ->
    {reply,ok,make(Subject,Topic,Value,S)};
handle_call({make,_,_,_},_,S) -> {reply,{error,no_session},S};
handle_call({negotiate,Name,Vs,Ms},From,#{context := C}=S) when C=/=undefined ->
    swarm_protocol:start(Name,Vs,Ms,From,S);
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% The origin follows the same forwarding rule as a receiver. Addressed
%% requests and ICE setup are a separate transport, not river traffic.
make(Subject0,Topic,Value,#{id := Id,context := #{session := Session},records := R}=S) ->
    Subject=case Subject0 of self -> Id;session -> Session;Device -> Device end,
    case {maps:find({Id,Subject,Topic},R),news(Topic)} of
        {{ok,#{value := Value}},false} -> S;  % nothing changed: nothing to tell
        _ -> sign_own(Subject,Topic,Value,S)
    end.
sign_own(Subject,Topic,Value,S) -> sign_own(Subject,Topic,Value,reception,S).
sign_own(Subject,Topic,Value,Via,#{id := Id,records := R}=S) ->
    Key={Id,Subject,Topic},
    Rev=max(utc(),case maps:find(Key,R) of {ok,#{revision := Old}} -> Old+1;error -> 1 end),
    sign_revision(Subject,Topic,Value,Via,Rev,S).
sign_revision(Subject,Topic,Value,Via,Rev,#{id := Id,context := C,private := Private}=S) ->
    Key={Id,Subject,Topic},
    try swarm_stall:measure({swarm_gossip_record,sign,5},fun() ->
        swarm_gossip_record:sign(C,Id,Private,{Subject,Topic,Value},Rev) end) of
        Packet ->
            Record=(swarm_gossip_record:new(Id,Subject,Topic,Value,Rev))#{packet => Packet},
            Definition=swarm_gossip_record:topic(Topic),
            Ready=case swarm_gossip_record:retained(Definition) of
                true ->
                    Stored=swarm_gossip_table:store(Key,Record,S),
                    swarm_gossip_store:maybe_save(Definition,Key,Packet,S),
                    Stored;
                false -> S
            end,
            case swarm_gossip_record:delivery(Definition) of
                river -> case swarm_gossip_river:should_forward(Record,Definition) of
                    true -> swarm_gossip_river:push(Definition,published,Record,swarm_direct_path:connected(),Ready);
                    false -> Ready
                end;
                neighbours -> swarm_gossip_send:broadcast(neighbour,undefined,Record,Ready),Ready;
                group -> swarm_gossip_send:to_group(published,Record,[],Ready),Ready;
                setup -> swarm_gossip_send:send_path(Via,Subject,Packet,Ready);
                path -> swarm_gossip_send:send_addressed(Subject,Topic,Value,Packet,Ready),Ready
            end
    catch _:Why ->
        %% Own records that cannot be signed (too large, invalid) are a local bug.
        logger:warning("Gossip: own ~ts record not signed (~p)",[Topic,Why]),
        S#{rejected := maps:get(rejected,S)+1}
    end.
%% The same value, a newer revision: the promise still stands.
renew_own(Topic,Seen,#{id := Id,records := R}=S) ->
    case maps:find({Id,Id,Topic},R) of
        {ok,#{value := V,revision := Rev}} when Rev=<Seen -> sign_own(Id,Topic,V,S);
        _ -> S
    end.

handle_cast(Message,#{context := C}=S) when C=/=undefined ->
    case swarm_gossip_work:cast(Message) of
        immediate -> handle_cast_now(Message,S);
        Class -> {noreply,swarm_gossip_work:put(Class,{cast,Message},S)}
    end;
handle_cast(Message,S) -> handle_cast_now(Message,S).


handle_cast_now({view,#{neighbours := Peers}=View},S) ->
    Known=maps:get(context,S)=/=undefined,
    Next0=S#{context := maps:with([session,invitation,join],View),peers := Peers,envelope => maps:get(envelope,View)},
    Next=case Known of true -> Next0;false -> swarm_gossip_store:put_back(Next0) end,
    %% Promises made before the Session was known are made now.
    {noreply,maps:fold(fun({Subject,Topic},Value,Acc) -> element(2,handle_cast_now({make,Subject,Topic,Value},Acc)) end,
        Next#{pending := #{}},maps:get(pending,Next))};
handle_cast_now({make,Subject,Topic,Value},#{context := undefined,pending := Pending}=S) ->
    {noreply,S#{pending := Pending#{{Subject,Topic} => Value}}};
%% Replay the records under a topic prefix, oldest first, to an owner that was
%% not running when they arrived (the stream host's publications, chat lines),
%% this Device's own from an earlier run included. Future deliveries are ordered after this replay.
handle_cast_now({replay,Prefix},#{records := Records}=S) when is_binary(Prefix) ->
    Size=byte_size(Prefix),
    Held=[R || #{topic := <<P:Size/binary,_/binary>>}=R <- maps:values(Records),P=:=Prefix],
    [swarm_gossip_events:deliver(R,undefined) ||
        R <- lists:sort(fun(#{revision := A},#{revision := B}) -> A=<B end,Held)],
    {noreply,S};
%% Requests, commands and reports are not repeated: only what has no end.
handle_cast_now({replay_lane,Lane},#{id := Id,records := Records}=S) ->
    [case Definition of
        #{forwarding := until_handled} -> swarm_gossip_owners:handled(R) orelse swarm_gossip_owners:offer(R,undefined);
        _ -> swarm_gossip_events:deliver(R,undefined)
     end || #{author := A,subject := Subject,topic := Topic}=R <- maps:values(Records),A=/=Id,
        swarm_gossip_owners:lane(Topic)=:=Lane,
        #{lifetime := infinity,subject := Kind}=Definition <- [swarm_gossip_record:topic(Topic)],Kind=/=device orelse Subject=:=Id],
    {noreply,S};
handle_cast_now({direct,Device,Topic,Value,{Caller,Tag}},#{context := Context}=S) ->
    Next=case Context of undefined -> S;_ -> sign_own(Device,Topic,Value,S) end,
    Caller ! {gossip_processed,Tag,erlang:monotonic_time(millisecond)},
    {noreply,Next};
handle_cast_now({group,Group,Members},S) ->
    Groups=maps:remove(Group,maps:get(groups,S,#{})),
    Next=S#{groups => case Members of [] -> Groups;_ -> Groups#{Group => Members} end},
    %% Members not yet listening when this was first sent get it now.
    [swarm_gossip_send:to_group(published,R,[],Next) ||
        #{author := A,value := #{<<"group">> := G}}=R <- maps:values(maps:get(records,Next)),
        G=:=Group,A=:=maps:get(id,Next,undefined)],
    {noreply,Next};
handle_cast_now(_,#{context := undefined}=S) -> {noreply,S};
handle_cast_now({make,Subject0,Topic,Value,Rev},#{id := Id,context := #{session := Session}}=S) ->
    Subject=case Subject0 of self -> Id;session -> Session;Device -> Device end,
    {noreply,sign_revision(Subject,Topic,Value,reception,Rev,S)};
handle_cast_now({make,Subject,Topic,Value},S) -> {noreply,make(Subject,Topic,Value,S)};
handle_cast_now({reroute,Device},S) ->
    ok=swarm_gossip_send:reroute(Device,S),
    {noreply,S};
handle_cast_now({fold,Peer,Summary},S) ->
    swarm_gossip_river:repair_send(Peer,fold,swarm_cose:encode(swarm_fold:to_wire(Summary)),S),
    {noreply,S};
handle_cast_now({renew,Topic,Seen},S) -> {noreply,renew_own(Topic,Seen,S)};
%% A link setup for Peer: the path promise, or the answer to its neighbour search.
handle_cast_now({path,Peer,Value,none},S) ->
    {noreply,sign_own(Peer,<<"path">>,Value,S)};
handle_cast_now({path,Peer,Value,Search},S) ->
    {noreply,sign_own(Peer,<<"neighbour_callback:",Search/binary>>,Value,callback,S)};
handle_cast_now({path_closed,Peer},#{tree := Tree,outbox := Box}=S) ->
    {noreply,swarm_gossip_receive:forget_neighbour(Peer,(swarm_gossip_river:forget(Peer,swarm_protocol:closed(Peer,S)))#{setup_pending => maps:remove(Peer,maps:get(setup_pending,S,#{})),
        tree := swarm_gossip_tree:drop(Peer,Tree),outbox := maps:filter(fun({_,P},_) -> P=/=Peer end,Box)})};
handle_cast_now({introduce,Peer,Search},#{id := Id}=S) ->
    Packet=ephemeral(Id,<<"neighbour_search:",Search/binary>>,true,S),
    swarm_gossip_introduction:start(Peer,Packet,S),
    {noreply,S};
handle_cast_now({pass_on,From,Device,Topic,Rev},#{records := Records}=S) ->
    case maps:find({Device,Device,Topic},Records) of
        {ok,#{revision := Rev}=Record} ->
            [swarm_gossip_send:broadcast(river,From,Record,S) || swarm_gossip_river:should_forward(Record,swarm_gossip_record:topic(Topic))];
        _ -> ok
    end,
    {noreply,S};
handle_cast_now({spares,Peer,Ids},#{context := C,peers := Peers}=S) when C=/=undefined ->
    case lists:member(Peer,Peers) of
        true -> _=send_neighbour(Peer,<<"spares">>,Ids,S);
        false -> ok
    end,
    {noreply,S};
handle_cast_now({neighbour,Peer,Join,Decision},S) ->
    _=send_neighbour(Peer,<<"neighbour">>,#{<<"join">> => Join,<<"decision">> => atom_to_binary(Decision)},S),
    {noreply,S};
handle_cast_now({direct,Device,Topic,Value},S) ->
    {noreply,sign_own(Device,Topic,Value,S)};
handle_cast_now(_,S) -> {noreply,S}.

%% Reception may carry addressed setup/control, never river records.
%% Transport counters are mirrored in bounded batches by their owner; the
%% graph itself has no sampler and does no network work.
handle_info({timeout,Ref,expire_read_routes},#{read_routes := Routes}=S) ->
    {noreply,S#{read_routes := swarm_read_routes:expire(Routes,Ref,utc())}};
handle_info({timeout,Ref,gossip_bulk},S) ->
    case swarm_gossip_work:tick(Ref,S) of
        {ok,Next} -> {noreply,swarm_gossip_work:schedule(bulk_batch(16,Next))};
        {stale,Next} -> {noreply,Next}
    end;
handle_info(flush_outbox,#{outbox := Box}=S) ->
    case maps:to_list(Box) of
        [] -> {noreply,S};
        [{{Kind,Peer}=Key,Items}|_] ->
            Size=case Kind of prune -> 32;_ -> 64 end,
            {Chunk,Rest}=lists:split(min(Size,length(Items)),Items),
            swarm_gossip_river:repair_send(Peer,Kind,iolist_to_binary(Chunk),S),
            Next=case Rest of [] -> maps:remove(Key,Box);_ -> Box#{Key := Rest} end,
            [erlang:send_after(5,self(),flush_outbox) || map_size(Next)>0],
            {noreply,S#{outbox := Next}}
    end;
handle_info({graft,Fp},#{waiting := Waiting,river_fp := Known}=S) ->
    case maps:take(Fp,Waiting) of
        {Peer,Rest} -> [swarm_gossip_river:repair_send(Peer,want,Fp,S) || not is_map_key(Fp,Known)],{noreply,S#{waiting := Rest}};
        error -> {noreply,S}
    end;
handle_info({forward,Packet},#{deferred := Pending,river_packets := Index,records := R,banned := B}=S) ->
    {Peers,Rest}=maps:take(Packet,Pending),
    case maps:find(Packet,Index) of
        {ok,Key={Author,_,Topic}} when not is_map_key(Author,B),Peers=/=[] ->
            Record=maps:get(Key,R),
            Connected=swarm_direct_path:connected(),
            [swarm_gossip_send:send_copies(river,forwarded,Record,[P || P <- Peers,lists:member(P,Connected)],S)
                || swarm_gossip_river:should_forward(Record,swarm_gossip_record:topic(Topic))];
        _ -> ok
    end,
    {noreply,S#{deferred := Rest}};
handle_info(repair,S) ->
    erlang:send_after(10000,self(),repair),
    {noreply,swarm_gossip_work:put(repair,repair,S)};
handle_info({sample_load,Due},S) ->
    Next=swarm_load:sample(Due,S),
    swarm_load:schedule(),{noreply,Next};
handle_info(publish_counters,S) ->
    swarm_published_state:publish(swarm_gossip_graph_state,(graph_state())#{scheduling => swarm_gossip_work:stats(S),synchronization => swarm_gossip_river:synchronization(S)}),
    erlang:send_after(1000,self(),publish_counters),{noreply,S};
handle_info({reception_delivery,_,Peer,Delivered},S) ->
    {noreply,try swarm_gossip_receive:datagram(reception,Peer,base64:decode(Delivered),S)
             catch _:_ -> swarm_gossip_receive:rejected(S) end};
handle_info({datagram,Peer,Sealed},S) -> {noreply,swarm_gossip_receive:datagram(udp,Peer,Sealed,S)};
%% A new path: each side sends its digest and the one holding more offers it (repair below). A neighbour
%% that sends none within GREET_MS may be older and still needs the full greeting.
handle_info({path_connected,Peer},#{context := C,greeting := G}=S) when C=/=undefined ->
    erlang:send_after(?GREET_MS,self(),{greet,Peer}),
    {noreply,swarm_gossip_river:probe(Peer,S#{greeting := G#{Peer => true}})};
handle_info({greet,Peer},#{greeting := G}=S) when is_map_key(Peer,G) ->
    {noreply,swarm_gossip_river:greet(Peer,S#{greeting := maps:remove(Peer,G)})};
handle_info({greet,_},S) -> {noreply,S};
%% Still missing records after asking: compare again.
handle_info({timeout,Ref,{state_resync,Peer}},S) -> {noreply,swarm_gossip_river:resync(Peer,Ref,S)};
handle_info({resync,Peer},S) -> swarm_gossip_river:repair_send(Peer,digest,swarm_gossip_river:digest(swarm_gossip_river:inventory(S)),S),{noreply,S};
handle_info({reception_event,_,connected},#{setup_pending := Pending}=S) ->
    {noreply,maps:fold(fun swarm_gossip_send:send_setup/3,S,Pending)};
handle_info({expire_introduction,Attempt},#{introductions := Routes}=S) ->
    {noreply,S#{introductions := maps:remove(Attempt,Routes)}};
handle_info({protocol_timeout,Id},S) -> {noreply,swarm_protocol:timeout(Id,S)};
handle_info(_,S) -> {noreply,S}.

bulk_batch(0,S) -> S;
bulk_batch(N,S) ->
    case swarm_gossip_work:take(S) of
        empty -> S;
        {drop,Next} -> bulk_batch(N-1,Next);
        {work,{cast,Message},Next} ->
            {noreply,Ready}=handle_cast_now(Message,Next),bulk_batch(N-1,Ready);
        {work,{incoming,Via,Peer,Payload},Next} ->
            bulk_batch(N-1,swarm_gossip_receive:opened(Via,Peer,Payload,Next));
        {work,repair,Next} -> bulk_batch(N-1,swarm_stall:measure({swarm_gossip_river,check_neighbour,1},
            fun() -> swarm_gossip_river:check_neighbour(Next) end))
    end.


format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

send_neighbour(Peer,Topic,Value,S) ->
    Packet=ephemeral(Peer,Topic,Value,S),
    swarm_gossip_send:send_record(Peer,swarm_gossip_send:frame(neighbour,Packet),S).

ephemeral(Subject,Topic,Value,#{id := Id,private := Private,context := C}) ->
    swarm_gossip_record:sign(C,Id,Private,{Subject,Topic,Value},utc()).



%% A news topic's every record is new, even with the same value as before:
%% asking again after a decline, a second "next track".
news(Topic) -> maps:get(news,swarm_gossip_record:topic(Topic),false).


%% Record revisions and lifetimes use UTC.
utc() -> erlang:system_time(millisecond).
