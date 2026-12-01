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
%% Spreading is anti-entropy timed by Trickle (ba_trickle, RFC 6206): this
%% Device sends only a digest of its records to its neighbours, at most 3 s
%% apart, and skips a send after hearing two matching digests. A different
%% digest restarts the timer, and the two sides exchange a summary (key and
%% revision per record) and then only the records one of them lacks. A change
%% of this Device's records, or a newer record from a neighbour, changes its
%% digest, so news spreads hop by hop; a new Device catches up the same way.
%% Nothing is sent twice and nothing is repeated while records agree.
%%
%% topic/1 gives each kind its subject, lifetime and schema; deliver/1 hands
%% newer records to the module that decides what they mean.
-module(ba_gossip).
-behaviour(gen_server).
-export([start_link/0,promise/2,promise/3,observe/3,kept/3,renew/2,lapsed/2,lapse_delay/3,request/2,request_now/2,direct/3,answer/4,history/0,history_in/1,view/1,values/1,about/2,newest/2,heard/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
%% Pure parts, for tests.
-export([sign/5,check/3,digest/1,key_id/1,lapsed/3,targets/3,synced/2]).
-define(IMIN_MS,250).
-define(IMAX_MS,3000).
-define(K,2).
-define(SKEW_MS,300000).
%% Per message, so one sealed message fits one datagram (about 1.2 kB; ba_direct_path).
%% At most 24 fixed-width IDs and 64-bit revisions fit in a sealed summary.
-define(SUMMARY_MAX,24).
-define(RECORDS_MAX,1).
%% Every record fits one datagram (PLAN 4c step 2): a signed record of at most
%% this many bytes, sealed alone in a records message, stays under ?DATAGRAM.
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
%% The budget for one sealed gossip message: one datagram (ba_direct_path).
-define(BUDGET,1100).
-define(DATAGRAM,1200).
%% How long "not kept" about a promise stands unanswered before it lapses:
%% the earliest that distributed Erlang declares a silent node down
%% (net_ticktime 60 s, checked every 15 s: down after 45-75 s).
-define(LAPSE_MS,45000).
%% How recent a stopping Device's own records must be to be repeated.
-define(LAST_WORDS_MS,5000).
%% The whole key range, for a summary's first and last part.
-define(FIRST,<<"00000000000000000000000000000000">>).
-define(LAST,<<"FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF">>).
%% A chat line takes part in the digest exchange only this long, so a lost
%% datagram is still repaired; after that it stays in this Device's history
%% without crossing the network again. A Device that joins later gets the
%% history once, from the first Device it meets (history/0, ba_reads).
-define(CHAT_SYNC_MS,60000).
%% A Device whose gossip came through Reception this recently is answered the
%% same way: it has no path yet (send/3).
-define(FIRST_CONTACT_MS,30000).
%% The history handed over: the newest lines that fit one read (ba_reads).
-define(HISTORY_BYTES,20000).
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
%% A request to one Device, as a record addressed to it.
request(Device,Payload) -> cast({make,Device,new_request(),Payload}).
%% The same, signed and sent before returning: for a Device about to stop.
request_now(Devices,Payload) -> gen_server:call(ba_session_scope:ref(?MODULE),{request_now,Devices,Payload},5000).
%% A record for Device alone (a topic marked direct): signed and checked like
%% any record, sent only to that Device (its direct path, else Reception),
%% never kept, passed on or put in a digest. Nothing repairs a lost one; the
%% sender repeats what matters (ONE_MESSAGING_PATH: stream setup, answers).
direct(Device,Topic,Value) -> cast({direct,Device,Topic,Value}).
%% One block of an answer to Device's read (ba_reads).
answer(Device,Id,N,Value) -> direct(Device,<<"answer:",Id/binary,":",(integer_to_binary(N))/binary>>,Value).
%% This Device's chat history as signed records, newest first, as many as fit
%% one read: what it hands to a Device that has just joined (ba_reads).
history() -> gen_server:call(ba_session_scope:ref(?MODULE),history,2000).
%% Chat history handed over by another Device: each line is checked as the
%% record its author signed, and kept as history (not synced again).
history_in(Packets) when is_list(Packets) -> cast({history,Packets}).
%% From membership: the Session context (join, neighbours, removed Devices).
view(View) -> cast({view,View}).
%% When gossip last came from each neighbour: #{Peer => age in ms}.
heard() ->
    Now=mono(),
    try ets:select(ba_session_scope:table(?MODULE),[{{{heard,'$1'},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{P,Now-At} || {P,At} <- Rows])
    catch error:badarg -> #{} end.
%% The newest value per subject for a topic, #{Subject => Value}, read without the process.
values(Topic) ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{'_','$1',Topic},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{Subject,maps:get(value,R)} || {Subject,R} <- Rows])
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
        Rows -> [maps:with([author,value,revision],R) || R <- Rows]
    catch error:badarg -> [] end.
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    %% At a Session's orderly end (End, Leave, quit) the supervisor's stop
    %% then queues behind promises already made, such as the audio receiver's
    %% off air: they are signed and sent before this process stops, and
    %% terminate/2 repeats them through Reception.
    process_flag(trap_exit,true),
    ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Pub,Private}=ba_authentication:identity(),
    S=#{id => binary:encode_hex(Pub),private => Private,context => undefined,peers => [],records => #{},pending => #{},heard => #{},
        started => utc(),trickle => undefined,timer => undefined,rejected => 0},
    %% Started after membership: an authorized Session gives its view now, so
    %% this Device's own records are back before the Session start returns.
    %% Promises membership made while gossip was not running yet are made
    %% again on gossip_started.
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_started),
    case ba_session:current() of
        {ok,View} -> {noreply,Ready}=handle_cast({view,View},S),{ok,Ready};
        _ -> {ok,S}
    end.

%% Requests that must leave before this Device's Session stops (End): signed
%% and sent before the caller goes on.
handle_call({request_now,Peers,Payload},_,#{context := C}=S) when C=/=undefined ->
    {reply,ok,lists:foldl(fun(Device,Acc) -> make(Device,new_request(),Payload,Acc) end,S,Peers)};
handle_call({request_now,_,_},_,S) -> {reply,{error,no_session},S};
handle_call(history,_,#{records := R}=S) ->
    Lines=lists:reverse(lists:sort([{Rev,P} || {_,#{topic := T,revision := Rev,packet := P}} <- maps:to_list(R),is_chat(T)])),
    {Kept,_}=lists:foldl(fun({_,P},{Acc,Used}) ->
        case Used+byte_size(P)+8 =< ?HISTORY_BYTES of true -> {[P|Acc],Used+byte_size(P)+8};false -> {Acc,?HISTORY_BYTES} end
    end,{[],0},Lines),
    {reply,{ok,lists:reverse(Kept)},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% Signs this Device's record and pushes it once to the neighbours (and to its
%% subject, if it is addressed to one); the digest exchange then finds them in
%% agreement and reaches everyone else.
make(Subject0,Topic,Value,#{id := Id,context := #{session := Session},records := R}=S) ->
    Subject=case Subject0 of self -> Id;session -> Session;Device -> Device end,
    case maps:find({Id,Subject,Topic},R) of
        {ok,#{value := Value}} -> S;  % nothing changed: nothing to tell
        _ -> sign_own(Subject,Topic,Value,S)
    end.
sign_own(Subject,Topic,Value,#{id := Id,context := C,records := R}=S) ->
    Key={Id,Subject,Topic},
    Rev=max(utc(),case maps:find(Key,R) of {ok,#{revision := Old}} -> Old+1;error -> 1 end),
    try sign(C,Id,maps:get(private,S),{Subject,Topic,Value},Rev) of
        Packet ->
            Record=#{author => Id,subject => Subject,topic => Topic,value => Value,revision => Rev,packet => Packet},
            send_records_all(targets(maps:get(peers,S),Subject,Topic),[{key_id(Key),Packet}],S),
            [remember(Key,Packet,S) || remembered(Topic)],
            changed(store(Key,Record,S))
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
%% Where a new record goes at once: the neighbours, and a record addressed to
%% one Device also straight to it (ONE_MESSAGING_PATH 1), on its direct path or
%% through Reception. Hop by hop it could take several Trickle rounds to reach
%% a Device that is not a neighbour; a request or a stream setup takes one.
targets(Peers,Subject,Topic) ->
    case kind(Topic)=:=device andalso not lists:member(Subject,Peers) of
        true -> Peers++[Subject];
        false -> Peers
    end.
new_request() -> <<"request:",(binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>.

handle_cast({view,#{neighbours := Peers}=View},S) ->
    ba_direct_path:neighbours(Peers),
    Known=maps:get(context,S)=/=undefined,
    Next0=S#{context := maps:with([session,invitation,join],View),peers := Peers,envelope => maps:get(envelope,View)},
    Next=case Known of true -> Next0;false -> restore(Next0) end,
    Timed=case maps:get(trickle,S) of
        undefined -> schedule(Next#{trickle := ba_trickle:new(?IMIN_MS,?IMAX_MS,?K,mono())});
        _ -> Next
    end,
    %% Promises made before the Session was known are made now.
    {noreply,maps:fold(fun({Subject,Topic},Value,Acc) -> element(2,handle_cast({make,Subject,Topic,Value},Acc)) end,
        Timed#{pending := #{}},maps:get(pending,Timed))};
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
handle_cast({history,Packets},#{id := Id}=S) ->
    %% Only chat lines; the same checks as any record from a neighbour.
    Lines=[P || P <- lists:sublist(Packets,256),is_binary(P),
        case check(P,maps:get(context,S),utc()) of {ok,#{topic := T}} -> is_chat(T);_ -> false end],
    {noreply,exchange(Id,#{<<"kind">> => <<"records">>,<<"records">> => maps:from_list(lists:zip(lists:seq(1,length(Lines)),Lines))},S)};
handle_cast({direct,Device,Topic,Value},#{id := Id,context := C}=S) ->
    try sign(C,Id,maps:get(private,S),{Device,Topic,Value},utc()) of
        Packet -> send_records(Device,[{key_id({Id,Device,Topic}),Packet}],S),{noreply,S}
    catch _:Why -> logger:warning("Gossip: direct ~ts record not signed (~p)",[Topic,Why]),{noreply,rejected(S)}
    end;
handle_cast(_,S) -> {noreply,S}.

handle_info({trickle,Ref},#{timer := Ref,trickle := T}=S0) ->
    S=expire(S0),
    {Action,Next}=ba_trickle:fire(T,mono()),
    case Action of
        send -> send(maps:get(peers,S),#{<<"kind">> => <<"digest">>,<<"digest">> => digest(synced(maps:get(records,S),utc()))},S);
        quiet -> ok
    end,
    {noreply,schedule(S#{trickle := Next})};
%% A gossip message through Reception (text frames: base64), or a datagram
%% from a direct path.
handle_info({reception_delivery,_,Peer,Delivered},S) ->
    Sealed=base64:decode(Delivered),
    case opened(Sealed,S) of
        {ok,P} ->
            %% Through Reception: the neighbour has no working path to this
            %% Device just now.
            ba_direct_path:reception_used(Peer),
            Via=maps:get(via_reception,S,#{}),
            {noreply,received(Peer,P,S#{via_reception => Via#{Peer => mono()}})};
        error -> {noreply,rejected(S)}
    end;
handle_info({datagram,Peer,Sealed},S) ->
    case opened(Sealed,S) of
        {ok,P} -> {noreply,received(Peer,P,S)};
        error -> {noreply,rejected(S)}
    end;
handle_info(_,S) -> {noreply,S}.

opened(Sealed,#{context := #{session := Session},envelope := Key}) ->
    try
        Payload=ba_cose:decode(ba_cose:decrypt0(Key,<<?SEALED/binary,Session/binary>>,Sealed)),
        ok=valid_message(Payload),{ok,Payload}
    catch _:_ -> error end;
opened(_,_) -> error.
received(Peer,Payload,S0) ->
    S=encountered(Peer,S0),
    ets:insert(ba_session_scope:table(?MODULE),{{heard,Peer},mono()}),
    try exchange(Peer,Payload,expire(S)) catch _:_ -> rejected(S) end.
%% The first gossip from a Device is meeting it: membership lists it.
encountered(Peer,#{heard := Heard}=S) ->
    case maps:is_key(Peer,Heard) of
        true -> S;
        false ->
            gen_server:cast(ba_session_scope:ref(ba_session),{encountered,Peer,0}),
            ask_history(Peer,S#{heard := Heard#{Peer => true}})
    end.
%% A Device that has just joined (no chat yet) asks the Devices it meets for
%% their history, one at a time, until one hands some over or three had none.
ask_history(Peer,#{records := R}=S) ->
    case maps:get(history,S,0) of
        N when is_integer(N),N<3 ->
            case lists:any(fun(#{topic := T}) -> is_chat(T) end,maps:values(R)) of
                true -> S#{history => done};
                false ->
                    _=ba_session_scope:spawn(fun() ->
                        case ba_reads:read(Peer,#{<<"read">> => <<"chat">>},8000) of
                            {ok,[_|_]=Packets} -> history_in(Packets);
                            _ -> ok
                        end
                    end),
                    S#{history => N+1}
            end;
        _ -> S
    end.
rejected(S) -> S#{rejected := maps:get(rejected,S)+1}.

%% The three gossip messages, bounded.
valid_message(#{<<"kind">> := <<"digest">>,<<"digest">> := D}=M) when map_size(M)=:=2 ->
    true=ba_hex:valid(D,32),ok;
valid_message(#{<<"kind">> := <<"summary">>,<<"entries">> := E,<<"from">> := From,<<"to">> := To}=M)
        when map_size(M)=:=4,is_map(E),map_size(E)=<64 ->
    true=ba_hex:valid(From,32) andalso ba_hex:valid(To,32) andalso From=<To,
    maps:foreach(fun(Id,Rev) -> true=ba_hex:valid(Id,32) andalso Id>=From andalso Id=<To andalso is_integer(Rev) andalso Rev>0 end,E),ok;
valid_message(#{<<"kind">> := <<"records">>,<<"records">> := R}=M) when map_size(M)=:=2,is_map(R),map_size(R)=<16 ->
    maps:foreach(fun(Id,P) -> true=ba_hex:valid(Id,32) andalso is_binary(P) andalso byte_size(P)=<?RECORD_MAX end,R),ok;
%% Records to pass on to one Device (one hop; never a relay inside a relay).
valid_message(#{<<"kind">> := <<"relay">>,<<"to">> := To,<<"message">> := #{<<"kind">> := <<"records">>}=Inner}=M)
        when map_size(M)=:=3,is_binary(To),byte_size(To)=:=32 ->
    valid_message(Inner).

%% Last words: a direct path can lose datagrams in one direction for a while
%% (a neighbour's ICE restart), and gossip repairs that later. A stopping
%% Device cannot, so its own records of the last ?LAST_WORDS_MS go once more
%% through Reception.
terminate(_,#{context := #{},id := Id,records := R,peers := Peers}=S) ->
    Since=utc()-?LAST_WORDS_MS,
    Recent=[{key_id(K),P} || {K,#{author := A,revision := Rev,packet := P}} <- maps:to_list(R),A=:=Id,Rev>Since],
    [send_reception([Peer],#{<<"kind">> => <<"records">>,<<"records">> => maps:from_list(Chunk)},S)
        || Recent=/=[],Peer <- Peers,Chunk <- chunks(Recent,fun({_,P}) -> byte_size(P)+40 end)],
    ok;
terminate(_,_) -> ok.

format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% ---- Exchange -------------------------------------------------------------------
exchange(Peer,#{<<"kind">> := <<"digest">>,<<"digest">> := Digest},#{records := R,trickle := T}=S) ->
    case Digest=:=digest(synced(R,utc())) of
        true -> S#{trickle := ba_trickle:heard(T)};
        false -> send_summary(Peer,synced(R,utc()),S),schedule(S#{trickle := ba_trickle:reset(T,mono())})
    end;
%% What the peer holds: send it what it lacks; if it holds what this Device
%% lacks, this Device's summary lets it send those.
%% What the peer holds within a range of keys: send it what it lacks there.
%% Never answered with a summary: if the peer holds what this Device lacks,
%% this Device's next digest (sooner, Trickle restarted) brings the peer's
%% summary, so an exchange cannot loop.
exchange(Peer,#{<<"kind">> := <<"summary">>,<<"entries">> := Entries,<<"from">> := From,<<"to">> := To},#{records := R,trickle := T}=S) ->
    Mine=maps:from_list([{key_id(K),{K,Rev}} || {K,#{revision := Rev}} <- maps:to_list(synced(R,utc()))]),
    send_records(Peer,[{Id,maps:get(packet,maps:get(K,R))} || {Id,{K,Rev}} <- maps:to_list(Mine),
        Id>=From,Id=<To,maps:get(Id,Entries,0)<Rev],S),
    Behind=lists:any(fun({Id,Rev}) ->
        case maps:find(Id,Mine) of {ok,{_,Own}} -> Rev>Own;error -> true end
    end,maps:to_list(Entries)),
    case Behind of true -> schedule(S#{trickle := ba_trickle:reset(T,mono())});false -> S end;
%% Records a neighbour asked this Device to pass on: over this side's own
%% path only (no Reception, no further relay); the records prove themselves.
exchange(Peer,#{<<"kind">> := <<"relay">>,<<"to">> := Raw,<<"message">> := Inner},#{id := Id,context := #{session := Session},envelope := Key}=S) ->
    case binary:encode_hex(Raw) of
        Id -> exchange(Peer,Inner,S);
        To ->
            _=ba_direct_path:send(To,ba_cose:encrypt0(Key,<<?SEALED/binary,Session/binary>>,ba_cose:encode(Inner))),
            S
    end;
exchange(_,#{<<"kind">> := <<"records">>,<<"records">> := Packets},#{id := Id,context := C}=S) ->
    lists:foldl(fun(Packet,Acc) ->
        case check(Packet,C,utc()) of
            %% A direct record is for its subject alone: handed over, not kept.
            {ok,#{subject := Subj,topic := Topic}=Record} when ?DIRECT(Topic) ->
                [direct_in(Record) || Subj=:=Id],Acc;
            {ok,#{author := A,subject := Subj,topic := Topic,revision := Rev}=Record} ->
                Key={A,Subj,Topic},
                case maps:find(Key,maps:get(records,Acc)) of
                    {ok,#{revision := Old}} when Old>=Rev -> Acc;
                    _ ->
                        %% Kept whoever wrote it, so neighbours hold the same records.
                        %% This Device's own, back after a restart, is still what it
                        %% said: kept, not acted on again, and replaced by its next
                        %% promise. Records addressed to another Device are kept and
                        %% passed on, not acted on.
                        Stored=store(Key,Record#{packet => Packet},Acc),
                        [deliver(Record) || A=/=Id,kind(Topic)=/=device orelse Subj=:=Id,for_now(Topic,Rev,Acc)],
                        changed(Stored)
                end;
            error -> Acc#{rejected := maps:get(rejected,Acc)+1}
        end
    end,S,maps:values(Packets)).

%% A request is for the Device as it runs now: one signed before this Session
%% runtime started was handled then, or was meant for a membership that has
%% ended (a removed Device that rejoined). It is still kept and passed on.
for_now(<<"request:",_/binary>>,Rev,S) -> Rev>=maps:get(started,S,0);
for_now(_,_,_) -> true.

%% Pages partition the entire key space, including keys known only to the
%% receiver. Each page ends just before the next page's inclusive lower bound.
send_summary(Peer,R,S) ->
    Entries=lists:sort([{key_id(K),Rev} || {K,#{revision := Rev}} <- maps:to_list(R)]),
    send_summary_pages(Peer,chunks(Entries,fun(_) -> 1 end,?SUMMARY_MAX),?FIRST,S).
send_summary_pages(Peer,[Chunk],From,S) ->
    send_summary_page(Peer,Chunk,From,?LAST,S);
send_summary_pages(Peer,[Chunk|Rest],From,S) ->
    {To,_}=lists:last(Chunk),
    send_summary_page(Peer,Chunk,From,To,S),
    <<Key:128>>=binary:decode_hex(To),
    send_summary_pages(Peer,Rest,binary:encode_hex(<<(Key+1):128>>),S).
send_summary_page(Peer,Chunk,From,To,S) ->
    send([Peer],#{<<"kind">> => <<"summary">>,<<"entries">> => maps:from_list(Chunk),
        <<"from">> => From,<<"to">> => To},S).
send_records_all(Peers,Packets,S) -> [send_records(P,Packets,S) || P <- Peers],ok.
send_records(_,[],_) -> ok;
send_records(Peer,Packets,S) ->
    [send([Peer],#{<<"kind">> => <<"records">>,<<"records">> => maps:from_list(Chunk)},S)
        || Chunk <- chunks(Packets,fun({_,P}) -> byte_size(P)+40 end)],ok.
%% Gossip needs no sender identity: the seal shows a Session member sent it,
%% each record proves its author, and repeating a message changes nothing.
%% A direct path carries it when it can (one datagram); else Reception.
%% Without a path to a Device (owner 2026-11-30: Reception is only for the
%% first connection). Reception carries the first connection: while this
%% side's first path to it is set up, to a Device whose gossip just came
%% through Reception, and when no neighbour is connected. Otherwise records go
%% through the connected neighbours, which pass them on over their own path
%% (relay/5), and a digest or summary, a conversation between two Devices,
%% waits.
send([],_,_) -> ok;
send(Peers,Payload,#{context := #{session := Session},envelope := Key}=S) ->
    Sealed=ba_cose:encrypt0(Key,<<?SEALED/binary,Session/binary>>,ba_cose:encode(Payload)),
    Connected=[N || N <- maps:get(peers,S,[]),ba_direct_path:connected(N)],
    Via=maps:get(via_reception,S,#{}),Now=mono(),
    [case ba_direct_path:send(P,Sealed) of
        ok -> ok;
        {error,_} ->
            First=ba_direct_path:setting_up(P) orelse Now-maps:get(P,Via,Now-?FIRST_CONTACT_MS) < ?FIRST_CONTACT_MS,
            case {First orelse Connected--[P]=:=[],maps:get(<<"kind">>,Payload)} of
                {true,_} -> ba_reception:send(P,<<"session_gossip">>,base64:encode(Sealed));
                {false,<<"records">>} -> relay(P,Payload,Connected--[P],Sealed,S);
                _ -> ok
            end
     end || P <- Peers],ok.
%% Records for To, to the connected neighbours to pass on; Reception if the
%% wrapped message is too large for one datagram.
relay(To,Payload,Relays,Sealed,#{context := #{session := Session},envelope := Key}) ->
    Wrapped=ba_cose:encrypt0(Key,<<?SEALED/binary,Session/binary>>,
        ba_cose:encode(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},<<"message">> => Payload})),
    case lists:usort([ba_direct_path:send(R,Wrapped) || R <- Relays]) of
        [{error,too_large}] -> ba_reception:send(To,<<"session_gossip">>,base64:encode(Sealed));
        _ -> ok
    end.
send_reception(Peers,Payload,#{context := #{session := Session},envelope := Key}) ->
    Sealed=ba_cose:encrypt0(Key,<<?SEALED/binary,Session/binary>>,ba_cose:encode(Payload)),
    [ba_reception:send(P,<<"session_gossip">>,base64:encode(Sealed)) || P <- Peers],ok.
%% Packs items into messages within ?BUDGET by their estimated size; an item
%% over the budget goes alone. An empty list is one empty message: an empty
%% summary still tells "I hold nothing".
chunks(Items,Size) -> chunks(Items,Size,?BUDGET).
chunks([],_,_) -> [[]];
chunks(Items,Size,Budget) ->
    {Last,Done,_}=lists:foldl(fun(I,{Cur,Acc,Used}) ->
        N=Size(I),
        case Cur=/=[] andalso Used+N>Budget of
            true -> {[I],[lists:reverse(Cur)|Acc],N};
            false -> {[I|Cur],Acc,Used+N}
        end
    end,{[],[],0},Items),
    lists:reverse([lists:reverse(Last)|Done]).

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
store(Key,Record,#{records := R}=S) ->
    ets:insert(ba_session_scope:table(?MODULE),{Key,maps:without([packet],Record)}),
    case Record of
        #{subject := Peer,topic := <<"kept:publication:",Source/binary>>} ->
            audio_event({publication_observed,Peer,Source});
        _ -> ok
    end,
    S#{records := R#{Key => Record}}.
%% The digest changed: tell the neighbours soon.
changed(#{trickle := undefined}=S) -> S;
changed(#{trickle := T}=S) -> schedule(S#{trickle := ba_trickle:reset(T,mono())}).
%% Observations past their topic's lifetime are gone, on every Device alike.
expire(#{records := R}=S) ->
    Now=utc(),
    Gone=[K || {K,#{topic := Topic,revision := Rev}} <- maps:to_list(R),not alive(Topic,Rev,Now)],
    [ets:delete(ba_session_scope:table(?MODULE),K) || K <- Gone],
    S#{records := maps:without(Gone,R)}.
alive(Topic,Rev,Now) ->
    case maps:get(lifetime,topic(Topic)) of infinity -> true;Life -> Rev+Life>Now end.
schedule(#{trickle := T,timer := Old}=S) ->
    case Old of undefined -> ok;_ -> erlang:cancel_timer(Old) end,
    Ref=make_ref(),erlang:send_after(max(0,ba_trickle:due(T)-mono()),self(),{trickle,Ref}),
    S#{timer := Ref}.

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

%% The records that take part in the digest exchange: all but chat lines
%% older than ?CHAT_SYNC_MS (history, handed over once instead).
synced(R,Now) ->
    maps:filter(fun(_,#{topic := T,revision := Rev}) -> not (is_chat(T) andalso Now-Rev > ?CHAT_SYNC_MS) end,R).
is_chat(<<"chat:",_/binary>>) -> true;
is_chat(_) -> false.
%% One digest of everything this Device holds: equal digests, equal records.
digest(R) ->
    Entries=lists:sort([{key_id(K),Rev} || {K,#{revision := Rev}} <- maps:to_list(R)]),
    binary:encode_hex(binary:part(crypto:hash(sha256,term_to_binary(Entries)),0,16)).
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
%% A request board entry, as long as the board keeps it (a day).
topic(<<"board:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => 86400000,check => fun board/1};
%% A chat line, for an hour: a Device that joins later sees the last hour.
topic(<<"chat:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => 3600000,check => fun chat/1};
%% A request to one Device (rights, playback, End, ...), the same payload a
%% Session request carries; the addressed Device executes it once.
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
topic(<<"request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => device,lifetime => 60000,check => fun ba_requests:valid/1};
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
deliver(#{author := A,topic := <<"board:",Id/binary>>,value := #{<<"entry">> := Entry}}) ->
    membership(A,#{<<"kind">> => <<"board">>,<<"entries">> => #{Id => Entry}});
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
membership(Author,Payload) -> gen_server:cast(ba_session_scope:ref(ba_session),{session_request,Author,Payload}).
privileges(#{<<"held">> := Held}=V) when map_size(V)=:=1 -> true=ba_privileges:valid(Held),ok.
session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=ba_response_time:valid(Ms).
board(#{<<"entry">> := Entry}=V) when map_size(V)=:=1,is_binary(Entry),byte_size(Entry)=<830 -> ok.
chat(#{<<"text">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)>0,byte_size(Text)=<?CHAT_MAX ->
    true=is_list(unicode:characters_to_list(Text)),ok.
interest(#{<<"requested_ms">> := At}=V) when map_size(V)=:=1,is_integer(At),At>0 -> ok.
response(#{<<"count">> := N,<<"sum_ns">> := Sum}=V) when map_size(V)=:=2,
    is_integer(N),N>0,N=<1000000,is_integer(Sum),Sum>=0,Sum=<9007199254740991 -> ok.
