%% The records this Device holds for its Session, newest revision per
%% {author, subject, topic}: in the gossip process's state, for its work, and
%% in an ETS table, so any process can read them without asking it. Records
%% past their topic's lifetime are dropped here, on every Device alike, and
%% the Session's bans are kept current. Only the gossip process writes.
-module(swarm_gossip_table).
-export([table/0,store/3,records/1,values/1,newest/2,about/2,banned/0,banned/1]).
-type observation() :: #{author := binary(),revision := integer(),value := term()}.
-export_type([observation/0]).

table() -> swarm_session_scope:table(swarm_gossip).

%% ---- Reads, from any process --------------------------------------------------------
%% Project only the fields callers use. Signed packets and return routes
%% stay in ETS. Resolve the common topic once for the whole result.
-type row() :: {binary(),integer(),binary(),term()}.
-spec rows(binary() | '_',binary()) -> [row()].
rows(Subject,Topic) ->
    Match={{{'$1',Subject,Topic},#{revision => '$2',value => '$3',subject => '$4'}},
           [],[{{'$4','$2','$1','$3'}}]},
    try ets:select(table(),[Match]) of
        [] -> [];
        Rows ->
            Definition=swarm_gossip_record:topic(Topic),
            Now=utc(),
            [Row || {_,Rev,_,Value}=Row <- Rows,swarm_gossip_record:live(Definition,Value,Rev,Now)]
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

%% ---- Writes, inside the gossip process ----------------------------------------------
store(Key,Record,S0) ->
    #{records := R,river_packets := Packets,river_fp := Fps}=S=expire(S0,utc()),
    %% Only a new revision reaches store. Keep local receipt time out of
    %% signed records and never refresh it on a duplicate or unrelated traffic.
    View=case Record of
        #{topic := <<"rating">>} -> Record#{received_ms => erlang:monotonic_time(millisecond)};
        _ -> Record
    end,
    ets:insert(table(),{Key,View}),
    Rest=remove_river_packet(Key,R,Packets),
    RestFps=remove_fingerprint(Key,R,Fps),
    #{topic := Topic,packet := Packet}=Record,
    Definition=swarm_gossip_record:topic(Topic),
    {Index,Known}=case swarm_gossip_record:delivery(Definition) of
        river -> {Rest#{Packet => Key},RestFps#{swarm_gossip_river:fingerprint(Packet) => Packet}};
        _ -> {Rest,RestFps}
    end,
    Next=ban_changed(Record,S#{records := R#{Key => Record},river_packets := Index,river_fp := Known}),
    [swarm_published_state:notify(swarm_gossip_view) || Topic=:= <<"ban">>],
    swarm_gossip_events:stored(Record,Definition),
    Next.
%% The banned Devices: the newest ban record about each from any author.
ban_changed(#{topic := <<"ban">>,subject := Device},#{banned := Banned}=S) ->
    case newest(Device,<<"ban">>) of
        #{value := #{<<"banned">> := true}} ->
            ets:insert(table(),{{banned,Device},true}),
            S#{banned := Banned#{Device => true}};
        _ ->
            ets:delete(table(),{banned,Device}),
            S#{banned := maps:remove(Device,Banned)}
    end;
ban_changed(_,S) -> S.
%% Whether this Session bans Device, and every banned Device; read without the process.
banned(Device) ->
    try ets:member(table(),{banned,Device}) catch error:badarg -> false end.
banned() ->
    try ets:select(table(),[{{{banned,'$1'},'_'},[],['$1']}]) catch error:badarg -> [] end.
%% Observations past their topic's lifetime are gone, on every Device alike.
expire(#{next_expiry := Next}=S,Now) when Now<Next -> S;
expire(#{records := R,river_packets := Packets,river_fp := Fps}=S,Now) ->
    Gone=[K || {K,#{topic := Topic,value := Value,revision := Rev}} <- maps:to_list(R),not swarm_gossip_record:alive(Topic,Value,Rev,Now)],
    [ets:delete(table(),K) || K <- Gone],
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
        {ok,#{packet := Packet}} -> maps:remove(swarm_gossip_river:fingerprint(Packet),Fps);
        error -> Fps
    end.

utc() -> erlang:system_time(millisecond).
