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
-module(ba_session_gossip).
-behaviour(gen_server).
-export([start_link/0,promise/2,observe/3,view/1,values/1,execute/3]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Pure parts, for tests.
-export([sign/5,check/3,digest/1,key_id/1]).
-define(IMIN_MS,250).
-define(IMAX_MS,3000).
-define(K,2).
-define(SKEW_MS,300000).
%% Per message, so one sealed message fits one datagram (about 1.2 kB; ba_direct).
-define(SUMMARY_MAX,16).
-define(RECORDS_MAX,1).
-define(PACKET_MAX,6144).
-define(DOMAIN,<<"beamaudio-gossip-record/v3">>).
%% IDs are hex in the code and raw bytes on the wire.
-define(WIRE_HEX,[{<<"session">>,32},{<<"author">>,64},{<<"join">>,128}]).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% This Device's promise about itself, for the whole Session.
promise(Topic,Value) -> cast({make,self,Topic,Value}).
%% This Device's observation of a Device (its ID) or of the Session (session).
observe(Subject,Topic,Value) -> cast({make,Subject,Topic,Value}).
%% From membership: the Session context (join, neighbours, removed Devices).
view(View) -> cast({view,View}).
%% The newest value per subject for a topic, #{Subject => Value}, read without the process.
values(Topic) ->
    try ets:select(ba_session_scope:table(?MODULE),[{{{'_','$1',Topic},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{Subject,maps:get(value,R)} || {Subject,R} <- Rows])
    catch error:badarg -> #{} end.
%% Executor of the gossip exchange (ba_device_request): digest, summary, records.
execute(Peer,Payload,_Context) -> cast({exchange,Peer,Payload}).
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Pub,Private}=ba_device_store:identity(),
    %% Started after membership: an authorized Session gives its view now.
    case ba_session_membership:current() of {ok,View} -> view(View);_ -> ok end,
    {ok,#{id => binary:encode_hex(Pub),private => Private,context => undefined,peers => [],records => #{},pending => #{},
          trickle => undefined,timer => undefined,rejected => 0}}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({view,#{policy := P}},S) ->
    Peers=maps:keys(maps:get(peers,P,#{})),
    ba_direct:neighbours(Peers),
    Next=S#{context := maps:with([session,invitation,join,removed],P),peers := Peers},
    Timed=case maps:get(trickle,S) of
        undefined -> schedule(Next#{trickle := ba_trickle:new(?IMIN_MS,?IMAX_MS,?K,mono())});
        _ -> Next
    end,
    %% Promises made before the Session was known are made now.
    {noreply,maps:fold(fun({Subject,Topic},Value,Acc) -> element(2,handle_cast({make,Subject,Topic,Value},Acc)) end,
        Timed#{pending := #{}},maps:get(pending,Timed))};
handle_cast({make,Subject,Topic,Value},#{context := undefined,pending := Pending}=S) ->
    {noreply,S#{pending := Pending#{{Subject,Topic} => Value}}};
handle_cast(_,#{context := undefined}=S) -> {noreply,S};
handle_cast({make,Subject0,Topic,Value},#{id := Id,context := #{session := Session}=C,records := R}=S) ->
    Subject=case Subject0 of self -> Id;session -> Session;Device -> Device end,
    Key={Id,Subject,Topic},
    case maps:find(Key,R) of
        {ok,#{value := Value}} -> {noreply,S};  % nothing changed: nothing to tell
        Found ->
            Rev=max(utc(),case Found of {ok,#{revision := Old}} -> Old+1;error -> 1 end),
            try sign(C,Id,maps:get(private,S),{Subject,Topic,Value},Rev) of
                Packet ->
                    Record=#{author => Id,subject => Subject,topic => Topic,value => Value,revision => Rev,packet => Packet},
                    {noreply,changed(store(Key,Record,S))}
            catch _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
            end
    end;
handle_cast({exchange,Peer,Payload},S) ->
    try {noreply,exchange(Peer,Payload,expire(S))}
    catch _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
    end;
handle_cast(_,S) -> {noreply,S}.

handle_info({trickle,Ref},#{timer := Ref,trickle := T}=S0) ->
    S=expire(S0),
    {Action,Next}=ba_trickle:fire(T,mono()),
    case Action of
        send -> send(maps:get(peers,S),#{<<"kind">> => <<"digest">>,<<"digest">> => digest(maps:get(records,S))});
        quiet -> ok
    end,
    {noreply,schedule(S#{trickle := Next})};
handle_info(_,S) -> {noreply,S}.

format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% ---- Exchange -------------------------------------------------------------------
exchange(Peer,#{<<"kind">> := <<"digest">>,<<"digest">> := Digest},#{records := R,trickle := T}=S) ->
    case Digest=:=digest(R) of
        true -> S#{trickle := ba_trickle:heard(T)};
        false -> send_summary(Peer,R),schedule(S#{trickle := ba_trickle:reset(T,mono())})
    end;
%% What the peer holds: send it what it lacks; if it holds what this Device
%% lacks, this Device's summary lets it send those.
exchange(Peer,#{<<"kind">> := <<"summary">>,<<"entries">> := Entries},#{records := R}=S) ->
    Mine=maps:from_list([{key_id(K),{K,Rev}} || {K,#{revision := Rev}} <- maps:to_list(R)]),
    send_records(Peer,[{Id,maps:get(packet,maps:get(K,R))} || {Id,{K,Rev}} <- maps:to_list(Mine),maps:get(Id,Entries,0)<Rev]),
    Behind=lists:any(fun({Id,Rev}) ->
        case maps:find(Id,Mine) of {ok,{_,Own}} -> Rev>Own;error -> true end
    end,maps:to_list(Entries)),
    case Behind of true -> send_summary(Peer,R);false -> ok end,
    S;
exchange(_,#{<<"kind">> := <<"records">>,<<"records">> := Packets},#{id := Id,context := C}=S) ->
    lists:foldl(fun(Packet,Acc) ->
        case check(Packet,C,utc()) of
            {ok,#{author := Id}} -> Acc;  % this Device's own, back from elsewhere
            {ok,#{author := A,subject := Subj,topic := Topic,revision := Rev}=Record} ->
                Key={A,Subj,Topic},
                case maps:find(Key,maps:get(records,Acc)) of
                    {ok,#{revision := Old}} when Old>=Rev -> Acc;
                    _ -> deliver(Record),changed(store(Key,Record#{packet => Packet},Acc))
                end;
            error -> Acc#{rejected := maps:get(rejected,Acc)+1}
        end
    end,S,maps:values(Packets)).

send_summary(Peer,R) ->
    Entries=[{key_id(K),Rev} || {K,#{revision := Rev}} <- maps:to_list(R)],
    [send([Peer],#{<<"kind">> => <<"summary">>,<<"entries">> => maps:from_list(Chunk)}) || Chunk <- chunks(Entries,?SUMMARY_MAX)],ok.
%% Control messages carry no arrays: records travel as #{KeyId => Packet}.
send_records(_,[]) -> ok;
send_records(Peer,Packets) ->
    [send([Peer],#{<<"kind">> => <<"records">>,<<"records">> => maps:from_list(Chunk)}) || Chunk <- chunks(Packets,?RECORDS_MAX)],ok.
send([],_) -> ok;
send(Peers,Payload) -> ba_session_control:session_request(Peers,Payload).
%% An empty list is one empty chunk: an empty summary still tells "I hold nothing".
chunks(L,N) when length(L)=<N -> [L];
chunks(L,N) -> {A,B}=lists:split(N,L),[A|chunks(B,N)].

%% ---- Store -----------------------------------------------------------------------
store(Key,Record,#{records := R}=S) ->
    ets:insert(ba_session_scope:table(?MODULE),{Key,maps:without([packet],Record)}),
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
%% A COSE_Sign1 (ba_cose) in CBOR. The subject is not sent: the topic says
%% whose it is (the author's own, or the Session's).
sign(#{session := Session,join := Join},Author,Private,{Subject,Topic,Value},Rev) ->
    ok=valid(Author,Subject,Topic,Value,Session),
    Body=#{<<"v">> => 3,<<"session">> => Session,<<"author">> => Author,<<"join">> => Join,
           <<"topic">> => Topic,<<"value">> => Value,<<"revision">> => Rev},
    Packet=ba_cose:sign1(?DOMAIN,ba_cose:fields(to_wire,Body,?WIRE_HEX),Private),
    true=byte_size(Packet)=<?PACKET_MAX,Packet.

%% {ok, Record} for a valid, signed, live record of this Session; else error.
check(Packet,#{session := Session,invitation := Invitation}=C,Now) ->
    try
        true=is_binary(Packet) andalso byte_size(Packet)=<?PACKET_MAX,
        #{<<"author">> := Claimed}=ba_cose:peek(Packet),
        true=is_binary(Claimed) andalso byte_size(Claimed)=:=32,
        Wire=ba_cose:verify1(?DOMAIN,Packet,Claimed),
        ba_session_passport:exact(Wire,[<<"v">>,<<"session">>,<<"author">>,<<"join">>,<<"topic">>,<<"value">>,<<"revision">>]),
        #{<<"v">> := 3,<<"session">> := Session,<<"author">> := Author,<<"join">> := Join,
          <<"topic">> := Topic,<<"value">> := Value,<<"revision">> := Rev}=ba_cose:fields(from_wire,Wire,?WIRE_HEX),
        Subject=subject(Topic,Author,Session),
        true=ba_session_passport:joined(Session,Author,Join,Invitation),
        false=lists:member(Author,maps:get(removed,C,[])),
        ok=valid(Author,Subject,Topic,Value,Session),
        true=is_integer(Rev) andalso Rev>0 andalso Rev=<Now+?SKEW_MS andalso alive(Topic,Rev,Now),
        {ok,#{author => Author,subject => Subject,topic => Topic,value => Value,revision => Rev}}
    catch _:_ -> error end.

subject(Topic,Author,Session) ->
    case maps:get(subject,topic(Topic)) of self -> Author;session -> Session end.

valid(Author,Subject,Topic,Value,Session) ->
    true=is_binary(Topic) andalso byte_size(Topic)=<160,
    #{subject := Kind,check := Check}=topic(Topic),
    true=case Kind of self -> Subject=:=Author;session -> Subject=:=Session end,
    ok=Check(Value).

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
topic(<<"playback">>) -> #{subject => self,lifetime => infinity,check => fun playback/1};
topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => self,lifetime => infinity,check => fun(V) -> publication(Source,V) end};
topic(<<"levels">>) -> #{subject => self,lifetime => 5000,check => fun levels/1};
%% Each request for fresh meters names when it was made, so each is news.
topic(<<"levels_interest">>) -> #{subject => session,lifetime => 5000,check => fun interest/1};
topic(<<"response">>) -> #{subject => session,lifetime => 160000,check => fun response/1}.

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    ba_contacts:observe_name(A,Name),gen_server:cast(ba_session_scope:ref(ba_session),{peer_name,A,Name});
deliver(#{author := A,topic := <<"playback">>,value := V,revision := R}) ->
    ba_response_time:remote_playback(A,V#{<<"revision">> => R});
deliver(#{author := A,topic := <<"publication:",Source/binary>>,value := V,revision := R}) ->
    case ba_session_scope:whereis(ba_audio_receiver) of
        undefined -> ok;
        Pid -> Pid ! {publication,A,V#{<<"source">> => Source,<<"revision">> => R}},ok
    end;
deliver(#{author := A,topic := <<"levels">>,value := V}) -> ba_audio_observer:reported_levels(A,V);
deliver(#{topic := <<"levels_interest">>}) -> ba_audio_observer:levels_interest();
deliver(#{author := A,topic := <<"response">>,value := V,revision := R}) ->
    ba_response_time:reported(A,V#{<<"revision">> => R}).

device(#{<<"name">> := Name,<<"playback_control">> := Offer,<<"audio_error">> := Error}=V)
        when map_size(V)=:=3,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256,is_boolean(Error) ->
    true=is_list(unicode:characters_to_list(Name)),
    true=lists:member(Offer,[null,<<"always">>,<<"ask">>]),ok.
playback(#{<<"playing">> := Playing,<<"failed">> := Failed,<<"started">> := Started}=V)
        when map_size(V)=:=3,is_boolean(Playing),is_boolean(Failed),is_boolean(Started),(not Started orelse Playing) -> ok.
publication(Source,#{<<"offer">> := Offer,<<"refresh_levels">> := Refresh}=V) when map_size(V)=:=2,is_boolean(Refresh) ->
    case Offer of
        null when not Refresh -> ok;
        #{<<"source">> := Source,<<"kind">> := <<"catalog.offer">>} -> ba_audio_stream_protocol:validate(Offer)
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
interest(#{<<"requested_ms">> := At}=V) when map_size(V)=:=1,is_integer(At),At>0 -> ok.
response(#{<<"count">> := N,<<"sum_ns">> := Sum}=V) when map_size(V)=:=2,
    is_integer(N),N>0,N=<1000000,is_integer(Sum),Sum>=0,Sum=<9007199254740991 -> ok.
