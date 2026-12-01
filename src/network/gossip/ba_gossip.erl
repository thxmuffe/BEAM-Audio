%% The Session's one gossip pattern (PLAN 4b; TERMINOLOGY "promises and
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
%% A new record goes once, over UDP, to every Device with a connected direct
%% path (its own active view and those that chose it). A receiver keeps the
%% newest revision and forwards it once, skipping the incoming neighbour. No
%% digests, replies or repair. When a new path connects, each side greets the
%% other once with every record it keeps that is still in force; the newer
%% ones flow on by the same rule. So a record reaches a Device that joined,
%% restarted or was not yet connected, without anyone asking for it.
%%
%% Requests and answers are records too: a Device wishes for a privilege or a
%% Session setting, a grant holder answers about that Device, a kick names the
%% Device asked to leave. Everyone keeps them, so every Device shows the same
%% state; only the Device a record is about acts on it. Nobody waits for a
%% reply (ARCHITECTURE "one way").
%%
%% topic/1 gives each kind its subject, lifetime and schema; deliver/1 hands
%% newer records to the module that decides what they mean.
-module(ba_gossip).
-behaviour(gen_server).
-export([start_link/0,promise/2,promise/3,observe/3,observe_now/3,kept/3,renew/2,lapsed/2,lapse_delay/3,request/2,direct/3,answer/4,view/1,values/1,records/1,about/2,newest/2,heard/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Pure parts, for tests.
-export([sign/5,check/3,lapsed/3]).
-define(SKEW_MS,300000).
%% Every record fits one datagram (PLAN 4c step 2): a signed record of at most
%% this many bytes, sealed alone in a records message, stays under the limit.
%% Nothing is split, by gossip or by IP; each topic keeps its values within it.
-define(RECORD_MAX,1090).
%% Within it: a chat line's text, and a path promise's candidates in all.
-define(CHAT_MAX,800).
-define(PATH_CANDIDATES,640).
%% Signed with the Session ID as COSE external AAD: bound to it, not sent.
-define(DOMAIN,<<"beamaudio-gossip-record/v4:">>).
%% Gossip messages are sealed for the Session under their own AAD, so they
%% are never confused with Session-control packets.
-define(SEALED,<<"beamaudio-gossip/v1:">>).
%% How long "not kept" about a promise stands unanswered before it lapses:
%% the earliest that distributed Erlang declares a silent node down
%% (net_ticktime 60 s, checked every 15 s: down after 45-75 s).
-define(LAPSE_MS,45000).
%% Sessions whose own records a Device keeps (remember/3).
-define(OWN_SESSIONS,32).
%% IDs are hex in the code and raw bytes on the wire.
-define(WIRE_HEX,[{<<"author">>,64},{<<"join">>,128}]).
%% Topics sent only to their subject and never kept (direct/3).
-define(DIRECT(T),(binary_part(T,0,min(7,byte_size(T)))=:= <<"answer:">> orelse binary_part(T,0,min(7,byte_size(T)))=:= <<"listen:">>
    orelse binary_part(T,0,min(7,byte_size(T)))=:= <<"stream:">>)).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% This Device's promise about itself, for the whole Session.
promise(Topic,Value) -> cast({make,self,Topic,Value}).
%% This Device's promise to one Device (its ID), such as its direct path to it.
promise(Device,Topic,Value) -> cast({make,Device,Topic,Value}).
%% This Device's observation of a Device (its ID) or of the Session (session).
observe(Subject,Topic,Value) -> cast({make,Subject,Topic,Value}).
%% ---- Kept promises -------------------------------------------------------------------
%% One rule for every promise others act on (TERMINOLOGY "kept promises"):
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
lapse_delay(Author,Topic,Rev) -> lapse_wait(Rev,about(Author,<<"kept:",Topic/binary>>),utc()).
lapsed(Rev,Observations,Now) -> lapse_wait(Rev,Observations,Now)=:=0.
%% The newest observation for this revision decides, by time. A newer
%% "kept" cancels "not kept"; a different revision has its own observations.
lapse_wait(Rev,Observations,Now) ->
    About=lists:reverse(lists:keysort(1,[{R,K} || #{revision := R,value := #{<<"revision">> := P,<<"kept">> := K}} <- Observations,P=:=Rev])),
    case About of
        [{At,false}|_] -> max(0,At+?LAPSE_MS-Now);
        _ -> undefined
    end.
promise_revision(Author,Topic) ->
    try ets:lookup(ba_session_scope:table(?MODULE),{Author,Author,Topic}) of
        [{_,#{revision := Rev}}] -> Rev;
        [] -> undefined
    catch error:badarg -> undefined end.
%% A read of one Device's private state (ba_reads), addressed to it.
request(Device,Payload) -> cast({make,Device,new_request(),Payload}).
%% An observation signed and sent before returning: for a Device about to stop.
observe_now(Subject,Topic,Value) -> gen_server:call(ba_session_scope:ref(?MODULE),{make,Subject,Topic,Value},5000).
%% A record for Device alone (a topic marked direct): signed and checked like
%% any record, sent only to that Device (its direct path, else Reception),
%% never kept or passed on. Nothing repairs a lost one; the
%% sender repeats what matters (ONE_MESSAGING_PATH: stream setup, answers).
direct(Device,Topic,Value) -> cast({direct,Device,Topic,Value}).
%% One block of an answer to Device's read (ba_reads).
answer(Device,Id,N,Value) -> direct(Device,<<"answer:",Id/binary,":",(integer_to_binary(N))/binary>>,Value).
%% From membership: the Session context (join, neighbours, removed Devices).
view(View) -> cast({view,View}).
%% When gossip last came from each neighbour: #{Peer => age in ms}.
heard() ->
    Now=mono(),
    try ets:select(ba_session_scope:table(?MODULE),[{{{heard,'$1'},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{P,Now-At} || {P,At} <- Rows])
    catch error:badarg -> #{} end.
%% Every live record on a topic: [#{author, subject, value, revision}].
records(Topic) ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{'_','_',Topic},'$1'},[],['$1']}]) of
        Rows -> Now=utc(),[maps:with([author,subject,value,revision],R) || #{revision := Rev}=R <- Rows,alive(Topic,Rev,Now)]
    catch error:badarg -> [] end.
%% The newest value per subject for a topic, #{Subject => Value}, read without the process.
values(Topic) ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{'_','$1',Topic},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> Now=utc(),maps:from_list([{Subject,V} || {Subject,#{value := V,revision := Rev}} <- Rows,alive(Topic,Rev,Now)])
    catch error:badarg -> #{} end.
%% The newest record about Subject on Topic from any author, or undefined.
newest(Subject,Topic) ->
    case lists:reverse(lists:sort([{R,A,V} || #{revision := R,author := A,value := V} <- about(Subject,Topic)])) of
        [{R,A,V}|_] -> #{revision => R,author => A,value => V};
        [] -> undefined
    end.
%% Every author's newest record about Subject on Topic: [#{author, value, revision}].
about(Subject,Topic) ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{'_',Subject,Topic},'$1'},[],['$1']}]) of
        Rows -> Now=utc(),[maps:with([author,value,revision],R) || #{revision := Rev}=R <- Rows,alive(Topic,Rev,Now)]
    catch error:badarg -> [] end.
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    %% At a Session's orderly end (End, Leave, quit) the supervisor's stop
    %% then queues behind promises already made, such as the audio receiver's
    %% off air: they are signed and sent before this process stops.
    process_flag(trap_exit,true),
    ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Pub,Private}=ba_authentication:identity(),
    S=#{id => binary:encode_hex(Pub),private => Private,context => undefined,peers => [],records => #{},pending => #{},heard => #{},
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

%% A record that must leave before this Device's Session stops (Kick
%% everyone): signed and sent before the caller goes on.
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
sign_own(Subject,Topic,Value,#{id := Id,context := C,records := R}=S) ->
    Key={Id,Subject,Topic},
    Rev=max(utc(),case maps:find(Key,R) of {ok,#{revision := Old}} -> Old+1;error -> 1 end),
    try sign(C,Id,maps:get(private,S),{Subject,Topic,Value},Rev) of
        Packet ->
            Record=#{author => Id,subject => Subject,topic => Topic,value => Value,revision => Rev,packet => Packet},
            Stored=store(Key,Record,S),
            [remember(Key,Packet,S) || remembered(Topic)],
            case route(Topic) of
                river -> forward(undefined,Packet,Stored),Stored;
                setup -> send_setup(Subject,Packet,Stored);
                addressed -> send_target(Subject,control(Packet),Stored),Stored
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

handle_cast({view,#{neighbours := Peers}=View},#{peers := Old}=S) ->
    [ba_direct_path:neighbours(Peers) || Peers=/=Old],
    Known=maps:get(context,S)=/=undefined,
    Next0=S#{context := maps:with([session,invitation,join],View),peers := Peers,envelope => maps:get(envelope,View)},
    Next=case Known of true -> Next0;false -> restore(Next0) end,
    %% Promises made before the Session was known are made now.
    {noreply,maps:fold(fun({Subject,Topic},Value,Acc) -> element(2,handle_cast({make,Subject,Topic,Value},Acc)) end,
        Next#{pending := #{}},maps:get(pending,Next))};
handle_cast({make,Subject,Topic,Value},#{context := undefined,pending := Pending}=S) ->
    {noreply,S#{pending := Pending#{{Subject,Topic} => Value}}};
%% Replay remote publications to a receiver that was not running when
%% they arrived. Future deliveries are ordered after this replay.
handle_cast(audio_publications,#{records := Records,id := Id}=S) ->
    maps:foreach(fun
        (_,#{author := A,topic := <<"publication:",_/binary>>}=R) when A=/=Id ->
            audio_event(publication_event(R));
        (_,_) -> ok
    end,Records),
    {noreply,S};
handle_cast(_,#{context := undefined}=S) -> {noreply,S};
handle_cast({make,Subject,Topic,Value},S) -> {noreply,make(Subject,Topic,Value,S)};
handle_cast({renew,Topic,Seen},S) -> {noreply,renew_own(Topic,Seen,S)};
handle_cast({direct,Device,Topic,Value},#{id := Id,context := C}=S) ->
    try sign(C,Id,maps:get(private,S),{Device,Topic,Value},utc()) of
        Packet -> send_target(Device,control(Packet),S),{noreply,S}
    catch _:Why -> logger:warning("Gossip: direct ~ts record not signed (~p)",[Topic,Why]),{noreply,rejected(S)}
    end;
handle_cast(_,S) -> {noreply,S}.

%% Reception may carry addressed setup/control, never river records.
handle_info({reception_delivery,_,Peer,Delivered},S) ->
    try datagram(reception,Peer,base64:decode(Delivered),S)
    catch _:_ -> {noreply,rejected(S)} end;
handle_info({datagram,Peer,Sealed},S) -> datagram(udp,Peer,Sealed,S);
%% A new path: greet the neighbour once with what this Device keeps.
handle_info({path_connected,Peer},#{context := C,records := R}=S) when C=/=undefined ->
    Now=utc(),
    [_=ba_direct_path:send(Peer,seal(#{<<"kind">> => <<"river">>,<<"record">> => {bytes,P}},S))
        || #{packet := P,topic := T,revision := Rev} <- maps:values(R),route(T)=:=river,alive(T,Rev,Now)],
    {noreply,S};
handle_info({reception_event,_,connected},#{setup_pending := Pending}=S) ->
    {noreply,maps:fold(fun send_setup/3,S,Pending)};
handle_info(_,S) -> {noreply,S}.

datagram(Via,Peer,Sealed,#{context := #{session := Session},envelope := Key}=S) ->
    try ba_cose:decode(ba_cose:decrypt0(Key,<<?SEALED/binary,Session/binary>>,Sealed)) of
        Payload -> {noreply,receive_packet(Via,Peer,Payload,S)}
    catch _:_ -> {noreply,rejected(S)} end;
datagram(_,_,_,S) -> {noreply,rejected(S)}.

receive_packet(udp,Peer,#{<<"kind">> := <<"river">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(river,Peer,Packet,S);
receive_packet(_,Peer,#{<<"kind">> := <<"control">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(control,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"relay">>,<<"to">> := Raw,
        <<"message">> := #{<<"kind">> := <<"control">>,<<"record">> := Packet}=Inner}=M,#{id := Id}=S)
        when map_size(M)=:=3,map_size(Inner)=:=2,is_binary(Raw),byte_size(Raw)=:=32 ->
    %% Separate, one-hop relay for addressed control. The signed subject
    %% must be the destination. A relay never turns a control message into gossip.
    To=binary:encode_hex(Raw),
    case check(Packet,maps:get(context,S),utc()) of
        {ok,#{subject := To,topic := Topic}} ->
            case route(Topic) of
                addressed when To=:=Id -> accept(control,Peer,Packet,S);
                addressed -> _=ba_direct_path:send(To,seal(Inner,S)),S;
                _ -> rejected(S)
            end;
        _ -> rejected(S)
    end;
receive_packet(_,_,_,S) -> rejected(S).

accept(Channel,Peer,Packet,#{context := C,id := Id}=S) ->
    case check(Packet,C,utc()) of
        {ok,#{topic := Topic,subject := Subject}=Record} ->
            case {Channel,route(Topic)} of
                {river,river} -> keep(Peer,Packet,Record,heard_from(Peer,S));
                {control,Mode} when Mode=/=river,Subject=:=Id ->
                    Ready=heard_from(Peer,S),
                    case ?DIRECT(Topic) of
                        true -> direct_in(Record),Ready;
                        false -> keep(Peer,Packet,Record,Ready)
                    end;
                _ -> rejected(S)
            end;
        error -> rejected(S)
    end.

%% Store before forwarding so a cycle or concurrent duplicate cannot resend.
keep(Peer,Packet,#{author := A,subject := Subj,topic := Topic,revision := Rev}=Record,#{id := Id,records := R}=S) ->
    Key={A,Subj,Topic},
    case maps:find(Key,R) of
        {ok,#{revision := Old}} when Old>=Rev -> S;
        _ ->
            Stored=store(Key,Record#{packet => Packet},S),
            [forward(Peer,Packet,Stored) || A=/=Id,route(Topic)=:=river],
            [deliver(Record) || A=/=Id,(kind(Topic)=/=device orelse Subj=:=Id),for_now(Topic,Rev,S)],
            Stored
    end.

%% A request, kick or playback step signed before this Session runtime began
%% is not for it (the kick that sent it away, before it rejoined).
for_now(Topic,Rev,S) ->
    case maps:get(now_only,topic(Topic),false) of
        true -> Rev>=maps:get(started,S,0);
        false -> true
    end.

heard_from(Peer,#{heard := Heard}=S) ->
    ets:insert(ba_session_scope:table(?MODULE),{{heard,Peer},mono()}),
    case maps:is_key(Peer,Heard) of
        true -> S;
        false ->
            gen_server:cast(ba_session_scope:ref(ba_session),{encountered,Peer,0}),
            S#{heard := Heard#{Peer => true}}
    end.
rejected(S) -> S#{rejected := maps:get(rejected,S)+1}.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

route(<<"path">>) -> setup;
route(<<"request:",_/binary>>) -> addressed;
route(Topic) when ?DIRECT(Topic) -> addressed;
route(_) -> river.

forward(From,Packet,S) ->
    case ba_direct_path:connected()--[From] of
        [] -> ok;
        Others ->
            Sealed=seal(#{<<"kind">> => <<"river">>,<<"record">> => {bytes,Packet}},S),
            [_=ba_direct_path:send(Peer,Sealed) || Peer <- Others],ok
    end.

%% Requests, media signalling and answers retain their addressed path.
control(Packet) -> #{<<"kind">> => <<"control">>,<<"record">> => {bytes,Packet}}.
seal(Payload,#{context := #{session := Session},envelope := Key}) ->
    ba_cose:encrypt0(Key,<<?SEALED/binary,Session/binary>>,ba_cose:encode(Payload)).
send_reception(To,Payload,S) ->
    ba_reception:send(To,<<"session_gossip">>,base64:encode(seal(Payload,S))).
%% An ICE offer generated while the signalling socket is unavailable has
%% not been sent. Hand off only the latest offer when the socket reopens.
send_setup(To,Packet,S) ->
    Pending=maps:get(setup_pending,S,#{}),
    Next=case send_reception(To,control(Packet),S) of
        ok -> maps:remove(To,Pending);
        {error,_} -> Pending#{To => Packet}
    end,
    S#{setup_pending => Next}.
send_target(To,Payload,#{peers := Peers}=S) ->
    Sealed=seal(Payload,S),
    case ba_direct_path:send(To,Sealed) of
        ok -> ok;
        {error,_} ->
            Relays=[P || P <- Peers,P=/=To,ba_direct_path:connected(P)],
            case ba_direct_path:setting_up(To) orelse Relays=:=[] of
                true -> send_reception(To,Payload,S);
                false ->
                    Wrapped=seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},<<"message">> => Payload},S),
                    case [ba_direct_path:send(P,Wrapped) || P <- Relays] of
                        [{error,too_large}|_] -> send_reception(To,Payload,S);
                        _ -> ok
                    end
            end
    end.

%% ---- Own records ---------------------------------------------------------------------
%% A Device remembers its own word: its promises and the Session settings it
%% wrote (topics that never expire and are not addressed to one Device) are
%% saved and put back, signed as they were, when its Session starts again. A
%% newer record from anyone still wins. Records by others are not saved.
remembered(Topic) ->
    #{subject := Kind,lifetime := Life}=topic(Topic),Life=:=infinity andalso Kind=/=device.
remember(Key,Packet,#{context := #{session := Session}}) ->
    try
        All=ba_device_store:load(gossip_own,#{}),
        Own=maps:get(records,maps:get(Session,All,#{}),#{}),
        Others=lists:sublist(lists:reverse(lists:keysort(2,[{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,All))])),?OWN_SESSIONS-1),
        ok=ba_device_store:save(gossip_own,(maps:with([K || {K,_} <- Others],All))#{
            Session => #{records => Own#{key_id(Key) => Packet},at => utc()}})
    catch _:_ -> ok end.
restore(#{id := Id,context := #{session := Session}=C}=S) ->
    Saved=try maps:get(records,maps:get(Session,ba_device_store:load(gossip_own,#{}),#{}),#{}) catch _:_ -> #{} end,
    Restored=maps:fold(fun(_,Packet,Acc) ->
        case check(Packet,C,utc()) of
            {ok,#{author := Id,subject := Subj,topic := Topic}=Record} -> store({Id,Subj,Topic},Record#{packet => Packet},Acc);
            _ -> Acc
        end
    end,S,Saved),
    [gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed) || map_size(Saved)>0],
    Restored.

%% ---- Store -----------------------------------------------------------------------
store(Key,Record,S0) ->
    #{records := R}=S=expire(S0,utc()),
    ets:insert(ba_session_scope:table(?MODULE),{Key,Record}),
    case Record of
        #{subject := Peer,topic := <<"kept:publication:",Source/binary>>} ->
            audio_event({publication_observed,Peer,Source});
        _ -> ok
    end,
    S#{records := R#{Key => Record}}.
%% Observations past their topic's lifetime are gone, on every Device alike.
expire(#{next_expiry := Next}=S,Now) when Now<Next -> S;
expire(#{records := R}=S,Now) ->
    Gone=[K || {K,#{topic := Topic,revision := Rev}} <- maps:to_list(R),not alive(Topic,Rev,Now)],
    [ets:delete(ba_session_scope:table(?MODULE),K) || K <- Gone],
    S#{records := maps:without(Gone,R),next_expiry => Now+60000}.
%% A news topic's every record is new, even with the same value as before:
%% asking again after a decline, a second "next track".
news(Topic) -> maps:get(news,topic(Topic),false).
alive(Topic,Rev,Now) ->
    case maps:get(lifetime,topic(Topic)) of infinity -> true;Life -> Rev+Life>Now end.
%% ---- Records (pure) ----------------------------------------------------------------
%% A COSE_Sign1 (ba_cose) in CBOR. The subject is sent only for records
%% addressed to one Device; otherwise the topic says whose it is (the
%% author's own, or the Session's).
sign(#{session := Session,join := Join},Author,Private,{Subject,Topic,Value},Rev) ->
    ok=valid(Author,Subject,Topic,Value,Session),
    Base=#{<<"author">> => Author,<<"join">> => Join,<<"topic">> => Topic,<<"value">> => Value,<<"revision">> => Rev},
    Body=case kind(Topic) of device -> Base#{<<"subject">> => Subject};_ -> Base end,
    Packet=ba_cose:sign1(<<?DOMAIN/binary,Session/binary>>,ba_cose:fields(to_wire,Body,wire_hex(Topic)),Private),
    true=byte_size(Packet)=<?RECORD_MAX,Packet.

%% {ok, Record} for a valid, signed, live record of this Session; else error.
check(Packet,#{session := Session,invitation := Invitation},Now) ->
    try
        true=is_binary(Packet) andalso byte_size(Packet)=<?RECORD_MAX,
        #{<<"author">> := Claimed}=ba_cose:peek(Packet),
        true=is_binary(Claimed) andalso byte_size(Claimed)=:=32,
        Wire=ba_cose:verify1(<<?DOMAIN/binary,Session/binary>>,Packet,Claimed),
        #{<<"topic">> := Topic}=Wire,
        Addressed=[<<"subject">> || kind(Topic)=:=device],
        ba_json:exact(Wire,[<<"author">>,<<"join">>,<<"topic">>,<<"value">>,<<"revision">>|Addressed]),
        #{<<"author">> := Author,<<"join">> := Join,
          <<"value">> := Value,<<"revision">> := Rev}=Body=ba_cose:fields(from_wire,Wire,wire_hex(Topic)),
        Subject=case Addressed of [] -> subject(Topic,Author,Session);_ -> maps:get(<<"subject">>,Body) end,
        true=ba_authentication:joined(Session,Author,Join,Invitation),
        ok=valid(Author,Subject,Topic,Value,Session),
        true=is_integer(Rev) andalso Rev>0 andalso Rev=<Now+?SKEW_MS andalso alive(Topic,Rev,Now),
        {ok,#{author => Author,subject => Subject,topic => Topic,value => Value,revision => Rev}}
    catch _:_ -> error end.

subject(Topic,Author,Session) ->
    case kind(Topic) of self -> Author;session -> Session end.
kind(Topic) -> maps:get(subject,topic(Topic)).
wire_hex(Topic) ->
    case kind(Topic) of device -> [{<<"subject">>,64}|?WIRE_HEX];_ -> ?WIRE_HEX end.

valid(Author,Subject,Topic,Value,Session) ->
    true=is_binary(Topic) andalso byte_size(Topic)=<160,
    #{subject := Kind,check := Check}=topic(Topic),
    true=case Kind of self -> Subject=:=Author;session -> Subject=:=Session;
                      device -> ba_hex:valid(Subject,64) andalso Subject=/=Author end,
    ok=Check(Value).

key_id(Key) -> binary:encode_hex(binary:part(crypto:hash(sha256,term_to_binary(Key)),0,16)).

%% Revisions and lifetimes are Session time (UTC); the Trickle timer is monotonic.
utc() -> erlang:system_time(millisecond).
mono() -> erlang:monotonic_time(millisecond).

%% ---- Topics ----------------------------------------------------------------------
%% Whose subject each topic is about, how long it lives and its schema.
topic(<<"device">>) -> #{subject => self,lifetime => infinity,check => fun device/1};
%% Whether this Device is in the Session: true while it runs, false when it
%% leaves or shuts down (ba_join), so others see it gone at once.
topic(<<"here">>) -> #{subject => self,lifetime => infinity,check => fun(B) when is_boolean(B) -> ok end};
topic(<<"playback">>) -> #{subject => self,lifetime => infinity,check => fun playback/1};
topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => self,lifetime => infinity,check => fun(V) -> publication(Source,V) end};
topic(<<"levels">>) -> #{subject => self,lifetime => 5000,check => fun levels/1};
%% Each request for fresh meters names when it was made, so each is news.
topic(<<"levels_interest">>) -> #{subject => session,lifetime => 5000,check => fun interest/1};
topic(<<"response">>) -> #{subject => session,lifetime => 160000,check => fun response/1};
%% The privileges this Device holds (PLAN 4d): a promise nobody checks.
topic(<<"privileges">>) -> #{subject => self,lifetime => infinity,check => fun privileges/1};
%% Session settings a grant holder sets: the newest revision from any author stands.
topic(<<"session_name">>) -> #{subject => session,lifetime => infinity,check => fun session_name/1};
topic(<<"response_setting">>) -> #{subject => session,lifetime => infinity,check => fun response_setting/1};
%% This Device would like a privilege, or a Session setting a grant holder
%% writes. A grant holder answers; the wish stands until answered or asked again.
topic(<<"wish:",What/binary>>) -> #{subject => self,lifetime => infinity,news => true,check => wish(What)};
%% A grant holder's answer about one Device: held (given) or not (declined or
%% taken back). The Device follows the newest answer from any author.
topic(<<"privilege:",Wire/binary>>) ->
    true=ba_privileges:valid([Wire]),
    #{subject => device,lifetime => infinity,news => true,check => fun(#{<<"held">> := H}=V) when map_size(V)=:=1,is_boolean(H) -> ok end};
%% Leave, asked of one Device or of every Device; anyone may rejoin by the link.
topic(<<"kick">>) -> #{subject => device,lifetime => 60000,news => true,now_only => true,check => fun empty/1};
topic(<<"kick_everyone">>) -> #{subject => session,lifetime => 60000,news => true,now_only => true,check => fun empty/1};
%% Playback control of a Device's own system-audio publication, and its result.
topic(<<"playback_step">>) ->
    #{subject => device,lifetime => 30000,news => true,now_only => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_step">>}) end};
topic(<<"playback_result">>) ->
    #{subject => device,lifetime => 60000,news => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_result">>}) end};
%% A chat line, for an hour: a Device that joins later sees the last hour.
topic(<<"chat:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => 3600000,check => fun chat/1};
%% A Device's direct path to one neighbour: its ICE credentials and candidates,
%% and the neighbour's agent they answer (ba_direct_path). The newest one stands.
topic(<<"path">>) -> #{subject => device,lifetime => infinity,check => fun path/1};
%% Stream setup, direct between the two Devices (ba_stream_format): a
%% listener's endpoint for one attempt at a publisher's source, and the
%% publisher's answer; null means the listener stopped.
topic(<<"listen:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => infinity,check => fun ba_stream_format:check_listen/1};
topic(<<"stream:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => infinity,check => fun ba_stream_format:check_stream/1};
%% Whether a Device's promise on Promise, at the revision named, was kept,
%% addressed to that Device. Bound to a revision, it never misleads later.
topic(<<"kept:",Promise/binary>>) ->
    #{subject := self,lifetime := infinity}=topic(Promise),
    #{subject => device,lifetime => infinity,check => fun kept/1};
%% A read of one Device's private state (ba_reads), addressed to it.
topic(<<"request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => device,lifetime => 60000,now_only => true,check => fun ba_requests:valid/1};
%% One block of an answer to a read (ba_reads): never kept, so its lifetime
%% only bounds how late it may arrive.
topic(<<"answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),true=binary_to_integer(N)<32,
    #{subject => device,lifetime => 60000,check => fun answer/1}.

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    ba_saved_sessions:observe_name(A,Name),gen_server:cast(ba_session_scope:ref(ba_join),{peer_name,A,Name});
deliver(#{author := A,topic := <<"playback">>,value := V,revision := R}) ->
    ba_response_time:remote_playback(A,V#{<<"revision">> => R});
deliver(#{topic := <<"publication:",_/binary>>}=R) -> audio_event(publication_event(R));
deliver(#{author := A,topic := <<"levels">>,value := V}) -> ba_audio_observer:reported_levels(A,V);
deliver(#{topic := <<"levels_interest">>}) -> ba_audio_observer:levels_interest();
deliver(#{author := A,topic := <<"response">>,value := V,revision := R}) ->
    ba_response_time:reported(A,V#{<<"revision">> => R});
deliver(#{topic := <<"here">>}) -> gen_server:cast(ba_session_scope:ref(ba_session),refresh);
deliver(#{topic := T}) when T=:= <<"privileges">>;T=:= <<"session_name">>;T=:= <<"response_setting">> ->
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed);
deliver(#{author := A,topic := <<"wish:",What/binary>>,value := V}) -> session({wish,A,What,V});
deliver(#{topic := <<"privilege:",Wire/binary>>}) -> session({answered,Wire});
deliver(#{author := A,topic := T}) when T=:= <<"kick">>;T=:= <<"kick_everyone">> -> session({kicked,A});
deliver(#{author := A,topic := <<"playback_",Kind/binary>>,value := V,revision := R}) ->
    ba_playback_control:execute(A,V#{<<"kind">> => <<"playback_",Kind/binary>>},R);
deliver(#{author := A,topic := <<"chat:",Id/binary>>,value := #{<<"text">> := Text},revision := R}) ->
    case ba_session_scope:whereis(ba_chat) of
        undefined -> ok;
        Chat -> Chat ! {chat_line,A,Id,Text,R div 1000},ok
    end;
deliver(#{author := A,topic := <<"request:",_/binary>>,value := V,revision := R}) ->
    ba_requests:deliver(A,V,R);
deliver(#{author := A,topic := <<"path">>,value := V}) -> ba_direct_path:setup(A,V);
deliver(#{topic := <<"kept:",Promise/binary>>,value := #{<<"kept">> := false,<<"revision">> := Seen}}) ->
    keeper(Promise,Seen);
deliver(#{topic := <<"kept:",_/binary>>}) -> ok.
%% A direct record addressed to this Device.
direct_in(#{author := A,topic := <<"answer:",Block/binary>>,value := V}) ->
    <<ReadId:32/binary,":",N/binary>> = Block,
    ba_reads:answered(A,ReadId,binary_to_integer(N),V);
direct_in(#{author := A,topic := <<"listen:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{listen,Source,V});
direct_in(#{author := A,topic := <<"stream:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{stream,Source,V}).
stream_setup(Author,Revision,Setup) -> audio_event({stream_setup,Author,Revision,Setup}).

publication_event(#{author := A,topic := <<"publication:",Source/binary>>,value := V,revision := R}) ->
    {publication,A,V#{<<"source">> => Source,<<"revision">> => R}}.

%% The part of this Device that keeps each kind of promise answers "not kept".
keeper(<<"publication:",Source/binary>>,Seen) -> audio_event({not_kept,Source,Seen});
keeper(_,_) -> ok.

audio_event(Message) ->
    case ba_session_scope:whereis(ba_audio_receiver) of
        undefined -> ok;
        Pid -> Pid ! Message,ok
    end.

answer(#{<<"data">> := Data,<<"more">> := More}=V) when map_size(V)=:=2,is_binary(Data),byte_size(Data)=<760,is_boolean(More) -> ok.
path(#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs,<<"to">> := To}=V) when map_size(V)=:=4 ->
    [true=is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256 || X <- [U,P]],
    true=To=:=null orelse (is_binary(To) andalso byte_size(To)>0 andalso byte_size(To)=<256),
    true=is_map(Cs) andalso map_size(Cs)=<8,
    maps:foreach(fun(N,C) -> true=byte_size(N)=<2 andalso is_binary(C) andalso byte_size(C)=<256 end,Cs),
    true=lists:sum([byte_size(C) || C <- maps:values(Cs)])=<?PATH_CANDIDATES,ok.

kept(#{<<"kept">> := Kept,<<"revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Kept),is_integer(Rev),Rev>0,Rev=<9007199254740991 -> ok.
device(#{<<"name">> := Name,<<"playback_control">> := Offer,<<"audio_error">> := Error}=V)
        when map_size(V)=:=3,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256,is_boolean(Error) ->
    true=is_list(unicode:characters_to_list(Name)),
    true=lists:member(Offer,[null,<<"always">>,<<"ask">>]),ok.
playback(#{<<"playing">> := Playing,<<"failed">> := Failed,<<"started">> := Started}=V)
        when map_size(V)=:=3,is_boolean(Playing),is_boolean(Failed),is_boolean(Started),(not Started orelse Playing) -> ok.
publication(Source,#{<<"offer">> := Offer,<<"refresh_levels">> := Refresh}=V) when map_size(V)=:=2,is_boolean(Refresh) ->
    case Offer of
        null when not Refresh -> ok;
        #{<<"source">> := Source,<<"kind">> := <<"catalog.offer">>} -> ba_stream_format:validate(Offer)
    end.
levels(#{<<"levels">> := Levels,<<"sampled_at_ms">> := Time}=V)
        when map_size(V)=:=2,is_integer(Time),Time>0,Time=<9007199254740991,
             is_map(Levels),map_size(Levels)>0,map_size(Levels)=<3 ->
    maps:foreach(fun(Key,#{<<"peak_db">> := Peak,<<"rms_db">> := Rms,<<"meter_age_ms">> := Age}=Level) ->
        true=lists:member(Key,[<<"speaker">>,<<"microphone">>,<<"broadcast">>]),
        true=map_size(Level)=:=3,
        true=is_number(Peak) andalso Peak>= -96 andalso Peak=<48,
        true=is_number(Rms) andalso Rms>= -96 andalso Rms=<Peak,
        true=is_integer(Age) andalso Age>=0 andalso Age=<1000
    end,Levels),ok.
session(Event) -> gen_server:cast(ba_session_scope:ref(ba_session),Event).
privileges(#{<<"held">> := Held}=V) when map_size(V)=:=1 -> true=ba_privileges:valid(Held),ok.
session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=ba_response_time:valid(Ms).
empty(V) when V=:=#{} -> ok.
response_wish(#{<<"selection">> := Choice}=V) when map_size(V)=:=1 -> ok=ba_response_time:valid_selection(Choice);
response_wish(#{<<"response_ms">> := Ms}=V) when map_size(V)=:=1 -> ok=ba_response_time:valid(Ms).
%% What a wish may name: a privilege, or a Session setting and its value.
wish(<<"session_name">>) -> fun session_name/1;
wish(<<"response_setting">>) -> fun response_wish/1;
wish(Wire) -> true=ba_privileges:valid([Wire]),fun empty/1.
chat(#{<<"text">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)>0,byte_size(Text)=<?CHAT_MAX ->
    true=is_list(unicode:characters_to_list(Text)),ok.
interest(#{<<"requested_ms">> := At}=V) when map_size(V)=:=1,is_integer(At),At>0 -> ok.
response(#{<<"count">> := N,<<"sum_ns">> := Sum}=V) when map_size(V)=:=2,
    is_integer(N),N>0,N=<1000000,is_integer(Sum),Sum>=0,Sum=<9007199254740991 -> ok.
