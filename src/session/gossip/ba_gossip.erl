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
%% (ba_gossip_tree): that author's later records reach it as a fingerprint,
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
%% The parts: ba_gossip_record defines the record rules and signs and checks
%% records (who said it); ba_gossip_seal seals messages for the Session (who
%% may read it); ba_gossip_river forwards and repairs the records everyone
%% keeps; ba_gossip_send delivers a sealed message to one Device, to all
%% neighbours, through a relay or through Reception; ba_gossip_heard counts
%% what arrives and when; ba_gossip_events hands each accepted record to the
%% process that owns its meaning. This process holds the state they work on.
-module(ba_gossip).
-behaviour(gen_server).
-export([start_link/0,promise/2,fold/2,observe/3,response_setting/2,observe_now/3,kept/3,renew/2,lapsed/2,lapse_delay/3,request/2,direct/3,answer/4,view/1,values/1,records/1,about/2,newest/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
-export([introduce/2,continue_wish/4,neighbour/3,path/3,path_closed/1]).
-export([lapsed/3,banned/0,banned/1]).
-export([direct/4]).
-define(INTRODUCTION_HOPS,3).
-define(INTRODUCTION_FANOUT,2).
-define(INTRODUCTION_SPREAD_MS,250).
-define(MAX_INTRODUCTIONS,64).
%% How long "not kept" about a promise stands unanswered before it lapses:
%% the earliest that distributed Erlang declares a silent node down
%% (net_ticktime 60 s, checked every 15 s: down after 45-75 s).
-define(LAPSE_MS,45000).
-define(GREET_MS,2000).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

-type target() :: self | session | binary().
-type observation() :: #{author := binary(),revision := integer(),value := term()}.
-type session_view() :: #{session := binary(),invitation := binary(),join := binary(),
                          neighbours := [binary()],envelope := binary()}.

%% This Device's promise about itself, for the whole Session.
-spec promise(binary(),term()) -> ok.
promise(Topic,Value) -> cast({make,self,Topic,Value}).
%% A delay summary for the neighbour this Device answers a Watch through.
fold(Peer,Summary) -> cast({fold,Peer,Summary}).
%% This Device's observation of a Device (its ID) or of the Session (session).
-spec observe(target(),binary(),term()) -> ok.
observe(Subject,Topic,Value) -> cast({make,Subject,Topic,Value}).
-spec response_setting(map(),integer()) -> ok.
response_setting(Value,Rev) -> cast({response_setting,Value,Rev}).
%% ---- Kept promises -------------------------------------------------------------------
%% One rule for every promise others act on (DESIGN "kept promises"):
%%   - A Device that depends on another's promise and finds it not kept (it
%%     cannot open that Device's stream, say) observes so once, naming the
%%     promise's revision (kept/3). Finding it kept is observed too.
%%   - The observation is addressed to the promise's author, so every Device
%%     keeps it and only the author acts on it: the part of the author that
%%     keeps that promise answers by promising again (renew/2, as SWIM
%%     refutes a suspicion) or by promising otherwise.
%%   - Unanswered for ?LAPSE_MS, the promise has lapsed (lapsed/2): every Device
%%     stops acting on it and cleans up its own side. Nobody deletes it or
%%     speaks for its author; the author's next revision revives it.

%% This Device's observation that Author's current promise on Topic was kept or not.
-spec kept(binary(),binary(),boolean()) -> ok.
kept(Author,Topic,Kept) ->
    case promise_revision(Author,Topic) of
        undefined -> ok;
        Rev -> observe(Author,<<"kept:",Topic/binary>>,#{<<"kept">> => Kept,<<"revision">> => Rev})
    end.
%% This Device's promise on Topic made again with a new revision, unless it is
%% already newer than Seen: "still keeping it".
renew(Topic,Seen) -> cast({renew,Topic,Seen}).
%% Whether Author's current promise on Topic has lapsed.
lapsed(Author,Topic) ->
    case promise_revision(Author,Topic) of
        undefined -> false;
        Rev -> lapse_delay(Author,Topic,Rev)=:=0
    end.
-spec lapse_delay(binary(),binary(),integer()) -> non_neg_integer() | undefined.
lapse_delay(Author,Topic,Rev) -> lapse_wait(Rev,about(Author,<<"kept:",Topic/binary>>),utc()).
lapsed(Rev,Observations,Now) -> lapse_wait(Rev,Observations,Now)=:=0.
%% The newest observation for this revision decides, by time. A newer
%% "kept" cancels "not kept"; a different revision has its own observations.
lapse_wait(Rev,Observations,Now) ->
    %% Equal timestamps keep the last matching observation, as in the stable sort.
    Latest=lists:foldl(fun
        (#{revision := At,value := #{<<"revision">> := P,<<"kept">> := Kept}},Best)
                when P=:=Rev, Best=:=undefined orelse At>=element(1,Best) -> {At,Kept};
        (_,Best) -> Best
    end,undefined,Observations),
    case Latest of
        {At,false} -> max(0,At+?LAPSE_MS-Now);
        _ -> undefined
    end.
promise_revision(Author,Topic) ->
    try ets:lookup(ba_session_scope:table(?MODULE),{Author,Author,Topic}) of
        [{_,#{revision := Rev}}] -> Rev;
        [] -> undefined
    catch error:badarg -> undefined end.
%% A read of one Device's private state (ba_reads), addressed to it.
-spec request(binary(),map()) -> ok.
request(Device,Payload) -> cast({make,Device,new_request(),Payload}).
%% An observation signed and sent before returning: for a Device about to stop.
-spec observe_now(target(),binary(),term()) -> ok | {error,no_session}.
observe_now(Subject,Topic,Value) -> gen_server:call(ba_session_scope:ref(?MODULE),{make,Subject,Topic,Value},5000).
%% Stream setup and read answers use addressed delivery. Their topic
%% definitions make them transient so a sender can repeat the same value.
-spec direct(binary(),binary(),term()) -> ok.
direct(Device,Topic,Value) -> cast({direct,Device,Topic,Value}).
-spec direct(binary(),binary(),term(),term()) -> ok.
direct(Device,Topic,Value,Tag) -> cast({direct,Device,Topic,Value,{self(),Tag}}).
%% One block of an answer to Device's read (ba_reads).
-spec answer(binary(),binary(),non_neg_integer(),map()) -> ok.
answer(Device,Id,N,Value) -> direct(Device,<<"answer:",Id/binary,":",(integer_to_binary(N))/binary>>,Value).
%% Leave the Session-wide privilege and contact maps with membership.
-spec view(session_view()) -> ok.
view(View) -> cast({view,maps:with([session,invitation,join,neighbours,envelope],View)}).
%% Project only the fields callers use. Signed packets and return routes
%% stay in ETS. Resolve the common topic once for the whole result.
-type row() :: {binary(),integer(),binary(),term()}.
-spec rows(binary() | '_',binary()) -> [row()].
rows(Subject,Topic) ->
    Match={{{'$1',Subject,Topic},#{revision => '$2',value => '$3',subject => '$4'}},
           [],[{{'$4','$2','$1','$3'}}]},
    try ets:select(ba_session_scope:table(?MODULE),[Match]) of
        [] -> [];
        Rows ->
            Definition=ba_gossip_record:topic(Topic),
            Now=utc(),
            [Row || {_,Rev,_,Value}=Row <- Rows,ba_gossip_record:live(Definition,Value,Rev,Now)]
    catch error:badarg -> [] end.

-spec records(binary()) -> [#{author := binary(),subject := binary(),revision := integer(),value := term()}].
records(Topic) ->
    [#{subject => Subject,author => Author,revision => Rev,value => Value}
     || {Subject,Rev,Author,Value} <- rows('_',Topic)].

%% Both reads compare revision first and author second.
-spec values(binary()) -> #{binary() => term()}.
values(Topic) ->
    Latest=lists:foldl(fun({Subject,Rev,Author,Value},Acc) ->
        Candidate={Rev,Author,Value},
        case Acc of
            #{Subject := Current} when Current>=Candidate -> Acc;
            _ -> Acc#{Subject => Candidate}
        end
    end,#{},rows('_',Topic)),
    maps:map(fun(_,{_,_,Value}) -> Value end,Latest).

-spec newest(binary(),binary()) -> observation() | undefined.
newest(Subject,Topic) ->
    case rows(Subject,Topic) of
        [] -> undefined;
        Candidates ->
            {_,Rev,Author,Value}=lists:max(Candidates),
            #{revision => Rev,author => Author,value => Value}
    end.

-spec about(binary(),binary()) -> [observation()].
about(Subject,Topic) ->
    [#{author => Author,revision => Rev,value => Value}
     || {_,Rev,Author,Value} <- rows(Subject,Topic)].

cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

introduce(Peer,Search) -> cast({introduce,Peer,Search}).
continue_wish(From,Device,Wire,Rev) -> cast({continue_wish,From,Device,Wire,Rev}).
-spec neighbour(binary(),binary(),ba_gossip_record:decision()) -> ok.
neighbour(Peer,Join,Decision) -> cast({neighbour,Peer,Join,Decision}).
path(Peer,Value,Via) -> cast({path,Peer,Value,Via}).
path_closed(Peer) -> cast({path_closed,Peer}).

graph_state() ->
    #{relayed => lists:sort([P || {P,#{state := connected,route := server}} <- maps:to_list(ba_gossip_heard:connections())]),
      transport => ba_gossip_heard:transport_stats(),kinds => ba_gossip_heard:kind_stats()}.

init([]) ->
    %% At a Session's orderly end (End, Leave, quit) the supervisor's stop
    %% then queues behind promises already made, such as the audio receiver's
    %% off air: they are signed and sent before this process stops.
    process_flag(trap_exit,true),
    ba_published_state:open(ba_gossip_graph_state),
    erlang:send_after(rand:uniform(10000),self(),repair),
    erlang:send_after(1000,self(),publish_counters),
    Table=ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    ets:insert(Table,{transport_started_ms,utc()}),
    ba_published_state:publish(ba_gossip_graph_state,graph_state()),
    {Pub,Private}=ba_authentication:identity(),
    S=#{id => binary:encode_hex(Pub),private => Private,context => undefined,peers => [],records => #{},
        pending => #{},heard => #{},introductions => #{},neighbour_records => #{},banned => #{},river_packets => #{},river_fp => #{},greeting => #{},tree => ba_gossip_tree:new(),outbox => #{},waiting => #{},
        started => utc(),rejected => 0},
    %% Started after membership: an authorized Session gives its view now, so
    %% this Device's own records are back before the Session start returns.
    %% Promises membership made while gossip was not running yet are made
    %% again on gossip_started.
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_started),
    case ba_session:current() of
        {ok,View} -> {noreply,Ready}=handle_cast({view,View},S),{ok,Ready};
        _ -> {ok,S}
    end.

%% A record that must leave before this Device's Session stops (its own
%% departure): signed and sent before the caller goes on.
handle_call({make,Subject,Topic,Value},_,#{context := C}=S) when C=/=undefined ->
    {reply,ok,make(Subject,Topic,Value,S)};
handle_call({make,_,_,_},_,S) -> {reply,{error,no_session},S};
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
    try ba_gossip_record:sign(C,Id,Private,{Subject,Topic,Value},Rev) of
        Packet ->
            Record=(ba_gossip_record:new(Id,Subject,Topic,Value,Rev))#{packet => Packet},
            Definition=ba_gossip_record:topic(Topic),
            Ready=case ba_gossip_record:retained(Definition) of
                true ->
                    Stored=store(Key,Record,S),
                    [remember(Key,Packet,S) || remembered(Definition)],
                    Stored;
                false -> S
            end,
            case ba_gossip_record:delivery(Definition) of
                gossip -> case ba_gossip_river:should_forward(Record,Definition) of
                    true -> ba_gossip_river:push(Definition,published,Record,ba_direct_path:connected(),Ready);
                    false -> Ready
                end;
                neighbour -> ba_gossip_send:broadcast(neighbour,undefined,Record,Ready),Ready;
                setup -> ba_gossip_send:send_path(Via,Subject,Packet,Ready);
                addressed -> ba_gossip_send:send_addressed(Subject,Topic,Value,Packet,Ready),Ready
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
new_request() -> <<"request:",(binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>.

handle_cast({view,#{neighbours := Peers}=View},S) ->
    Known=maps:get(context,S)=/=undefined,
    Next0=S#{context := maps:with([session,invitation,join],View),peers := Peers,envelope => maps:get(envelope,View)},
    Next=case Known of true -> Next0;false -> restore(Next0) end,
    %% Promises made before the Session was known are made now.
    {noreply,maps:fold(fun({Subject,Topic},Value,Acc) -> element(2,handle_cast({make,Subject,Topic,Value},Acc)) end,
        Next#{pending := #{}},maps:get(pending,Next))};
handle_cast({make,Subject,Topic,Value},#{context := undefined,pending := Pending}=S) ->
    {noreply,S#{pending := Pending#{{Subject,Topic} => Value}}};
%% Replay other Devices' records under a topic prefix to an owner that was
%% not running when they arrived (the stream host's publications). Future
%% deliveries are ordered after this replay.
handle_cast({replay,Prefix},#{records := Records,id := Id}=S) when is_binary(Prefix) ->
    Size=byte_size(Prefix),
    maps:foreach(fun
        (_,#{author := A,topic := <<P:Size/binary,_/binary>>}=R) when A=/=Id,P=:=Prefix ->
            ba_gossip_events:deliver(R,undefined);
        (_,_) -> ok
    end,Records),
    {noreply,S};
handle_cast({direct,Device,Topic,Value,{Caller,Tag}},#{context := Context}=S) ->
    Next=case Context of undefined -> S;_ -> sign_own(Device,Topic,Value,S) end,
    Caller ! {gossip_processed,Tag,erlang:monotonic_time(millisecond)},
    {noreply,Next};
handle_cast(_,#{context := undefined}=S) -> {noreply,S};
handle_cast({response_setting,Value,Rev},#{context := #{session := Session}}=S) ->
    {noreply,sign_revision(Session,<<"response_setting">>,Value,reception,Rev,S)};
handle_cast({make,Subject,Topic,Value},S) -> {noreply,make(Subject,Topic,Value,S)};
handle_cast({fold,Peer,Summary},S) ->
    ba_gossip_river:repair_send(Peer,fold,ba_cose:encode(ba_fold:to_wire(Summary)),S),
    {noreply,S};
handle_cast({renew,Topic,Seen},S) -> {noreply,renew_own(Topic,Seen,S)};
handle_cast({path,Peer,Value,{callback,Search}},S) ->
    {noreply,sign_own(Peer,<<"neighbour_callback:",Search/binary>>,Value,callback,S)};
handle_cast({path,Peer,Value,reception},S) ->
    {noreply,sign_own(Peer,<<"path">>,Value,S)};
handle_cast({path_closed,Peer},#{tree := Tree,outbox := Box}=S) ->
    {noreply,forget_neighbour(Peer,S#{setup_pending => maps:remove(Peer,maps:get(setup_pending,S,#{})),
        tree := ba_gossip_tree:drop(Peer,Tree),outbox := maps:filter(fun({_,P},_) -> P=/=Peer end,Box)})};
handle_cast({introduce,Peer,Search},#{id := Id}=S) ->
    Packet=ephemeral(Id,<<"neighbour_search:",Search/binary>>,true,S),
    forward_introduction([Peer],?INTRODUCTION_HOPS,Packet,S),
    {noreply,S};
handle_cast({continue_wish,From,Device,Wire,Rev},#{records := Records}=S) ->
    Topic= <<"wish:",Wire/binary>>,
    case maps:find({Device,Device,Topic},Records) of
        {ok,#{revision := Rev}=Record} ->
            [ba_gossip_send:broadcast(river,From,Record,S) || ba_gossip_river:should_forward(Record,ba_gossip_record:topic(Topic))];
        _ -> ok
    end,
    {noreply,S};
handle_cast({neighbour,Peer,Join,Decision},S) ->
    Packet=ephemeral(Peer,<<"neighbour">>,#{<<"join">> => Join,<<"decision">> => atom_to_binary(Decision)},S),
    _=ba_gossip_send:send_record(Peer,ba_gossip_send:frame(neighbour,Packet),S),
    {noreply,S};
handle_cast({direct,Device,Topic,Value},S) ->
    {noreply,sign_own(Device,Topic,Value,S)};
handle_cast(_,S) -> {noreply,S}.

%% Reception may carry addressed setup/control, never river records.
%% Transport counters are mirrored in bounded batches by their owner; the
%% graph itself has no sampler and does no network work.
handle_info(flush_outbox,#{outbox := Box}=S) ->
    [[ba_gossip_river:repair_send(Peer,Kind,iolist_to_binary(Chunk),S) || Chunk <- ba_gossip_river:chunks(Items,case Kind of prune -> 32;_ -> 64 end)]
        || {{Kind,Peer},Items} <- maps:to_list(Box)],
    {noreply,S#{outbox := #{}}};
handle_info({graft,Fp},#{waiting := Waiting,river_fp := Known}=S) ->
    case maps:take(Fp,Waiting) of
        {Peer,Rest} -> [ba_gossip_river:repair_send(Peer,want,Fp,S) || not is_map_key(Fp,Known)],{noreply,S#{waiting := Rest}};
        error -> {noreply,S}
    end;
handle_info({forward,Packet},#{deferred := Pending,river_packets := Index,records := R,banned := B}=S) ->
    {Peers,Rest}=maps:take(Packet,Pending),
    case maps:find(Packet,Index) of
        {ok,Key={Author,_,Topic}} when not is_map_key(Author,B),Peers=/=[] ->
            Record=maps:get(Key,R),
            Connected=ba_direct_path:connected(),
            [ba_gossip_send:send_copies(river,forwarded,Record,[P || P <- Peers,lists:member(P,Connected)],S)
                || ba_gossip_river:should_forward(Record,ba_gossip_record:topic(Topic))];
        _ -> ok
    end,
    {noreply,S#{deferred := Rest}};
handle_info(repair,S) ->
    erlang:send_after(10000,self(),repair),
    {noreply,ba_gossip_river:check_neighbour(S)};
handle_info(publish_counters,S) ->
    ba_published_state:publish(ba_gossip_graph_state,graph_state()),
    erlang:send_after(1000,self(),publish_counters),{noreply,S};
handle_info({reception_delivery,_,Peer,Delivered},S) ->
    try datagram(reception,Peer,base64:decode(Delivered),S)
    catch _:_ -> {noreply,rejected(S)} end;
handle_info({datagram,Peer,Sealed},S) -> datagram(udp,Peer,Sealed,S);
%% A new path: each side sends its digest and the one holding more offers it (repair below). A neighbour
%% that sends none within GREET_MS may be older and still needs the full greeting.
handle_info({path_connected,Peer},#{context := C,greeting := G}=S) when C=/=undefined ->
    erlang:send_after(?GREET_MS,self(),{greet,Peer}),
    ba_gossip_river:repair_send(Peer,digest,ba_gossip_river:digest(ba_gossip_river:inventory(S)),S),
    {noreply,S#{greeting := G#{Peer => true}}};
handle_info({greet,Peer},#{greeting := G}=S) when is_map_key(Peer,G) ->
    {noreply,ba_gossip_river:greet(Peer,S#{greeting := maps:remove(Peer,G)})};
handle_info({greet,_},S) -> {noreply,S};
%% Still missing records after asking: compare again.
handle_info({resync,Peer},S) -> ba_gossip_river:repair_send(Peer,digest,ba_gossip_river:digest(ba_gossip_river:inventory(S)),S),{noreply,S};
handle_info({reception_event,_,connected},#{setup_pending := Pending}=S) ->
    {noreply,maps:fold(fun ba_gossip_send:send_setup/3,S,Pending)};
handle_info({expire_introduction,Attempt},#{introductions := Routes}=S) ->
    {noreply,S#{introductions := maps:remove(Attempt,Routes)}};
handle_info(_,S) -> {noreply,S}.

%% What this Device keeps, sent whole.
datagram(Via,Peer,Sealed,S) ->
    ba_gossip_heard:transport_count(received,Sealed,Peer),
    decode_datagram(Via,Peer,Sealed,S).

decode_datagram(Via,Peer,Sealed,#{context := #{session := Session},envelope := Key}=S) ->
    try ba_gossip_seal:open(Key,Session,Sealed) of
        Payload ->
            Next=receive_packet(Via,Peer,Payload,S),
            %% A valid packet proves contact with its delivering peer.
            %% Forwarded records contribute separately to author activity.
            case maps:get(rejected,Next)=:=maps:get(rejected,S) of
                true ->
                    Route=case Via of reception -> server;udp -> ba_direct_path:route(Peer) end,
                    ba_gossip_heard:remember_message(Peer,Route);
                false -> ok
            end,
            {noreply,Next}
    catch _:_ -> {noreply,rejected(S)} end;
decode_datagram(_,_,_,S) -> {noreply,rejected(S)}.

receive_packet(udp,Peer,#{<<"kind">> := Kind,<<"record">> := Data}=M,#{banned := B}=S)
        when map_size(M)=:=2,is_binary(Data),byte_size(Data)>0,(byte_size(Data) rem 16=:=0 orelse Kind=:= <<"fold">>),
             not is_map_key(Peer,B),
             ((Kind=:= <<"digest">> andalso byte_size(Data)=:=16) orelse
              (Kind=:= <<"offer">> andalso byte_size(Data)=<1024) orelse
              (Kind=:= <<"want">> andalso byte_size(Data)=<128) orelse
              (Kind=:= <<"fold">> andalso byte_size(Data)=<256) orelse
              (Kind=:= <<"announce">> andalso byte_size(Data)=<1024) orelse
              (Kind=:= <<"prune">> andalso byte_size(Data) rem 32=:=0 andalso byte_size(Data)=<1024)) ->
    case lists:member(Peer,ba_direct_path:connected()) of
        %% A sealed check from a connected Device is hearing it, even when nothing else is published.
        %% The guard above admits only the six literal repair names.
        true -> heard_from(Peer,ba_gossip_river:repair(binary_to_existing_atom(Kind),Data,Peer,S));
        false -> rejected(S)
    end;
receive_packet(udp,Peer,#{<<"kind">> := <<"river">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(river,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"introduce">>,<<"record">> := Packet,<<"hops">> := Hops}=M,S)
        when map_size(M)=:=3,is_integer(Hops),Hops>=0,Hops=< ?INTRODUCTION_HOPS ->
    accept({introduce,Hops},Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"neighbour">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(neighbour,Peer,Packet,S);
receive_packet(_,Peer,#{<<"kind">> := <<"control">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(control,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"relay">>,<<"to">> := Raw,
        <<"message">> := #{<<"kind">> := <<"control">>,<<"record">> := Packet}=Inner}=M,S)
        when map_size(M)=:=3,map_size(Inner)=:=2,is_binary(Raw),byte_size(Raw)=:=32 ->
    accept({relay,binary:encode_hex(Raw)},Peer,Packet,S);
receive_packet(_,_,_,S) -> rejected(S).

accept(Channel,Peer,Packet,#{context := C}=S) ->
    Now=utc(),
    case checked_record(Channel,Packet,C,Now,S) of
        %% A banned Device is heard by nobody: not its records, requests or path setup.
        {ok,#{author := Author}} when Author=/=map_get(id,S) andalso is_map_key(Author,map_get(banned,S)) ->
            rejected(S);
        {ok,#{topic := Topic}=Record} ->
            Definition=ba_gossip_record:topic(Topic),
            Next=receive_record(Channel,ba_gossip_record:delivery(Definition),Peer,Packet,Record,Definition,S),
            case maps:get(rejected,Next)=:=maps:get(rejected,S) of
                true ->
                    ba_gossip_heard:measure_received(Channel,Record,Packet,S),
                    ba_gossip_heard:trace_received(Record,S);
                false -> ok
            end,
            Next;
        error -> rejected(S)
    end.

%% The river delivers byte-identical copies through several neighbours.
%% Reuse verification only for the exact packet still retained in this Session.
checked_record(river,Packet,_,Now,#{river_packets := Packets,records := Records}) when is_map_key(Packet,Packets) ->
    Record=maps:get(maps:get(Packet,Packets),Records),
    case ba_gossip_record:valid_time(Record,Now) of
        true -> {ok,Record};
        false -> error
    end;
checked_record(_,Packet,C,Now,_) -> ba_gossip_record:check(Packet,C,Now).

receive_record(river,gossip,Peer,Packet,Record,Definition,S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record(control,setup,Peer,Packet,#{subject := Id,author := Peer}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,reception,S);
receive_record(control,addressed,Peer,Packet,#{subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record({relay,Id},addressed,Peer,Packet,#{subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record({relay,To},addressed,_,Packet,#{subject := To,topic := Topic,value := Value},_,S) ->
    _=case Topic of
        <<"collect_answer:",_/binary>> -> ba_gossip_send:send_addressed(To,Topic,Value,Packet,S);
        _ -> ba_gossip_send:try_direct(To,ba_gossip_send:seal(ba_gossip_send:control(Packet),S))
    end,S;
receive_record(neighbour,neighbour,Peer,Packet,#{author := Peer,subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,S);
receive_record(neighbour,neighbour,Peer,Packet,#{author := Peer,subject := Peer}=Record,Definition,S) ->
    case ba_direct_path:connected(Peer) of
        true -> receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
        false -> rejected(S)
    end;
receive_record({introduce,Hops},introduction,Peer,Packet,Record,_,S) ->
    receive_introduction(Peer,Hops,Packet,Record,S);
receive_record(_,_,_,_,_,_,S) -> rejected(S).

receive_local(Peer,Packet,Record,Definition,Via,S) ->
    case ba_gossip_record:retained(Definition) of
        true -> keep(Peer,Packet,Record,Definition,Via,S);
        false -> ba_gossip_events:deliver(Record,Via),S
    end.

%% Store before delivery or forwarding so that duplicates do not act twice.
keep(Peer,Packet,#{author := A,subject := Subj,topic := Topic,revision := Rev}=Record,Definition,Via,#{records := R}=S) ->
    Key={A,Subj,Topic},
    case maps:find(Key,R) of
        {ok,#{packet := Packet}} when is_map_key(Packet,map_get(deferred,S)) ->
            Pending=maps:get(deferred,S),
            S#{deferred := Pending#{Packet := lists:delete(Peer,maps:get(Packet,Pending))}};
        {ok,#{revision := Rev}} -> ba_gossip_river:prune_duplicate(Peer,Record,Definition,S);
        {ok,#{revision := Old}} when Old>Rev -> S;
        _ ->
            %% The first accepted request defines a loop-free reverse path.
            Routed=case maps:is_key(route,Definition) of true -> Record#{reply_via => Peer};false -> Record end,
            Stored=store(Key,Routed#{packet => Packet},S),
            applied(Peer,Key,Packet,Record,Definition,Via,Stored)
    end.

applied(_,_,_,#{author := Id},_,_,#{id := Id}=S) -> S;
applied(Peer,Key,Packet,#{author := Author,subject := Subj,revision := Rev}=Record,Definition,Via,#{id := Id}=S) ->
    Delivery=ba_gossip_record:delivery(Definition),
    [ba_gossip_heard:remember_river_activity(Author,Rev) || Delivery=:=gossip],
    case {Delivery,ba_gossip_record:forwarding(Definition)} of
        {gossip,until_handled} ->
            [ba_gossip_events:consider(Record,Peer) || ba_gossip_river:should_forward(Record,Definition)],S;
        {_,_} ->
            Next=case Delivery of
                gossip ->
                    case ba_gossip_river:should_forward(Record,Definition) of
                        true -> ba_gossip_river:forward_river(Peer,Record#{packet => Packet},Definition,S);
                        false -> S
                    end;
                neighbour -> remember_neighbour(Peer,Key,S);
                _ -> S
            end,
            [ba_gossip_events:deliver(Record#{from => Peer},Via) ||
                (maps:get(subject,Definition)=/=device orelse Subj=:=Id),for_now(Definition,Rev,S)],
            Next
    end.

%% A request or playback step signed before this Session runtime began is
%% not for it.
for_now(Definition,Rev,S) ->
    case maps:get(now_only,Definition,false) of
        true -> Rev>=maps:get(started,S,0);
        false -> true
    end.

heard_from(Peer,S) ->
    case ba_direct_path:connected(Peer) of true -> record_heard(Peer,S);false -> S end.
record_heard(Peer,#{heard := Heard}=S) ->
    ets:insert(ba_session_scope:table(?MODULE),{{heard,Peer},mono()}),
    case maps:is_key(Peer,Heard) of
        true -> S;
        false ->
            gen_server:cast(ba_session_scope:ref(ba_session),{encountered,Peer,0}),
            S#{heard := Heard#{Peer => true}}
    end.

remember_neighbour(Peer,Key,#{neighbour_records := Neighbours}=S) ->
    Keys=ordsets:add_element(Key,maps:get(Peer,Neighbours,[])),
    S#{neighbour_records := Neighbours#{Peer => Keys}}.

forget_neighbour(Peer,#{neighbour_records := Neighbours,records := Records,heard := Heard}=S) ->
    Keys=maps:get(Peer,Neighbours,[]),
    Table=ba_session_scope:table(?MODULE),
    [ets:delete(Table,Key) || Key <- [{heard,Peer}|Keys]],
    ba_gossip_events:path_closed(Peer),
    S#{neighbour_records := maps:remove(Peer,Neighbours),records := maps:without(Keys,Records),
       heard := maps:remove(Peer,Heard)}.
rejected(S) ->
    ba_gossip_heard:count_rejected(),
    S#{rejected := maps:get(rejected,S)+1}.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

ephemeral(Subject,Topic,Value,#{id := Id,private := Private,context := C}) ->
    ba_gossip_record:sign(C,Id,Private,{Subject,Topic,Value},utc()).

%% Deduplicate by author and search ID. A later spare can carry the same
%% search into another part of the graph without inviting a second callback.
receive_introduction(Peer,Hops,Packet,#{author := Origin,topic := <<"neighbour_search:",Search/binary>>,
        revision := Rev},#{id := Id,introductions := Seen}=S)
        when Origin=/=Id,map_size(Seen)<?MAX_INTRODUCTIONS ->
    Key={Origin,Search},
    case is_map_key(Key,Seen) of
        true -> S;
        false ->
            #{lifetime := Lifetime}=ba_gossip_record:topic(<<"neighbour_search:",Search/binary>>),
            erlang:send_after(Lifetime,self(),{expire_introduction,Key}),
            [gen_server:cast(ba_session_scope:ref(ba_session),{introduction,Origin,Search}) || Peer=/=Origin],
            case Hops>0 andalso utc()-Rev<?INTRODUCTION_SPREAD_MS of
                true ->
                    Next=ba_direct_path:connected()--[Peer,Origin],
                    Selected=lists:sublist(lists:sort([{rand:uniform(),N} || N <- Next]),?INTRODUCTION_FANOUT),
                    forward_introduction([N || {_,N} <- Selected],Hops-1,Packet,S);
                false -> ok
            end,
            S#{introductions := Seen#{Key => true}}
    end;
receive_introduction(_,_,_,_,S) -> S.

forward_introduction([],_,_,_) -> ok;
forward_introduction(Peers,Hops,Packet,S) ->
    Sealed=ba_gossip_send:seal((ba_gossip_send:frame(introduce,Packet))#{<<"hops">> => Hops},S),
    [ba_gossip_send:send_datagram(Peer,Sealed) || Peer <- Peers],ok.

%% ---- Own records ---------------------------------------------------------------------
%% A Device remembers its own word: its promises and the Session settings it
%% wrote (topics that never expire and are not addressed to one Device) are
%% saved and put back, signed as they were, when its Session starts again. A
%% newer record from anyone still wins. Records by others are not saved.
remembered(#{subject := Kind,lifetime := Life}=Definition) ->
    maps:get(remember,Definition,Life=:=infinity andalso Kind=/=device).
remember(Key,Packet,#{context := #{session := Session}}) ->
    ba_gossip_store:remember(Session,key_id(Key),Packet,utc()).
restore(#{id := Id,context := #{session := Session}=C}=S) ->
    Saved=try ba_gossip_store:restore(Session) catch _:_ -> #{} end,
    Restored=maps:fold(fun(_,Packet,Acc) ->
        case ba_gossip_record:check(Packet,C,utc()) of
            {ok,#{author := Id,subject := Subj,topic := Topic}=Record} ->
                case remembered(ba_gossip_record:topic(Topic)) of
                    true -> store({Id,Subj,Topic},Record#{packet => Packet},Acc);
                    false -> Acc
                end;
            _ -> Acc
        end
    end,S,Saved),
    [gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed) || map_size(Saved)>0],
    Restored.

%% ---- Store -----------------------------------------------------------------------
store(Key,Record,S0) ->
    #{records := R,river_packets := Packets,river_fp := Fps}=S=expire(S0,utc()),
    ets:insert(ba_session_scope:table(?MODULE),{Key,Record}),
    Rest=remove_river_packet(Key,R,Packets),
    RestFps=remove_fingerprint(Key,R,Fps),
    #{topic := Topic,packet := Packet}=Record,
    {Index,Known}=case ba_gossip_record:delivery(ba_gossip_record:topic(Topic)) of
        gossip -> {Rest#{Packet => Key},RestFps#{ba_gossip_river:fingerprint(Packet) => Packet}};
        _ -> {Rest,RestFps}
    end,
    Next=ban_changed(Record,S#{records := R#{Key => Record},river_packets := Index,river_fp := Known}),
    [ba_published_state:notify(ba_gossip_view) || Topic=:= <<"ban">>],
    ba_gossip_events:stored(Record),
    Next.
%% The banned Devices: the newest ban record about each from any author.
ban_changed(#{topic := <<"ban">>,subject := Device},#{banned := Banned}=S) ->
    case newest(Device,<<"ban">>) of
        #{value := #{<<"banned">> := true}} ->
            ets:insert(ba_session_scope:table(?MODULE),{{banned,Device},true}),
            S#{banned := Banned#{Device => true}};
        _ ->
            ets:delete(ba_session_scope:table(?MODULE),{banned,Device}),
            S#{banned := maps:remove(Device,Banned)}
    end;
ban_changed(_,S) -> S.
%% Whether this Session bans Device, and every banned Device; read without the process.
banned(Device) ->
    try ets:member(ba_session_scope:table(?MODULE),{banned,Device}) catch error:badarg -> false end.
banned() ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{banned,'$1'},'_'},[],['$1']}]) catch error:badarg -> [] end.
%% Observations past their topic's lifetime are gone, on every Device alike.
expire(#{next_expiry := Next}=S,Now) when Now<Next -> S;
expire(#{records := R,river_packets := Packets,river_fp := Fps}=S,Now) ->
    Gone=[K || {K,#{topic := Topic,value := Value,revision := Rev}} <- maps:to_list(R),not ba_gossip_record:alive(Topic,Value,Rev,Now)],
    [ets:delete(ba_session_scope:table(?MODULE),K) || K <- Gone],
    Index=lists:foldl(fun(Key,Acc) -> remove_river_packet(Key,R,Acc) end,Packets,Gone),
    Known=lists:foldl(fun(Key,Acc) -> remove_fingerprint(Key,R,Acc) end,Fps,Gone),
    S#{records := maps:without(Gone,R),river_packets := Index,river_fp := Known,next_expiry => Now+60000}.

remove_river_packet(Key,Records,Packets) ->
    case maps:find(Key,Records) of
        {ok,#{packet := Packet}} -> maps:remove(Packet,Packets);
        error -> Packets
    end.
remove_fingerprint(Key,Records,Fps) ->
    case maps:find(Key,Records) of
        {ok,#{packet := Packet}} -> maps:remove(ba_gossip_river:fingerprint(Packet),Fps);
        error -> Fps
    end.
%% A news topic's every record is new, even with the same value as before:
%% asking again after a decline, a second "next track".
news(Topic) -> maps:get(news,ba_gossip_record:topic(Topic),false).
key_id(Key) -> binary:encode_hex(binary:part(crypto:hash(sha256,term_to_binary(Key)),0,16)).

%% Record lifetimes use UTC. Local elapsed time uses the monotonic clock.
utc() -> erlang:system_time(millisecond).
mono() -> erlang:monotonic_time(millisecond).
