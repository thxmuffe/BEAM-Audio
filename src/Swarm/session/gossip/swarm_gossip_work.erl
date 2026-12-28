%% Bounded diagnostic/repair work inside the gossip owner. Classification is
%% only a scheduling hint: queued incoming frames still pass every wire check.
-module(swarm_gossip_work).
-export([cast/1,diagnostic/1,payload/1,put/3,tick/2,take/1,schedule/1,stats/1]).
%% What the owner can process (16 every ?TICK_MS) before report work is ?REPORT_AGE_MS old.
%% A graph of 100+ Devices arrives in bursts; a lost packet loses a report.
-define(LIMIT,1600).
-define(AGE_MS,2000).
-define(REPORT_AGE_MS,5000).
-define(TICK_MS,5).

cast({make,_,Topic,Value}) -> topic(Topic,Value);
cast({direct,_,Topic,Value}) -> topic(Topic,Value);
cast({make,_,Topic,Value,_}) -> topic(Topic,Value);
cast(_) -> immediate.
topic(<<"collect_request:",_/binary>>,_) -> report;
topic(<<"collect_answer:",_/binary>>,_) -> report;
topic(<<"watch_graph:",_/binary>>,_) -> report;
topic(<<"answer:",_/binary>>,_) -> report;
topic(<<"request:",_/binary>>,Read) ->
    case diagnostic(Read) of true -> report;false -> immediate end;
topic(_,_) -> immediate.

diagnostic(#{<<"read">> := <<"capabilities">>,<<"metrics">> := true}) -> true;
diagnostic(#{<<"read">> := Kind}) ->
    lists:member(Kind,[<<"inspect">>,<<"state">>,<<"joins">>,<<"streams">>,<<"levels">>,<<"summary">>]);
diagnostic(_) -> false.

payload(#{<<"kind">> := Kind}) when Kind=:= <<"digest">>;Kind=:= <<"offer">>;Kind=:= <<"want">>;
                                     Kind=:= <<"announce">>;Kind=:= <<"prune">> -> repair;
payload(#{<<"kind">> := <<"relay">>,<<"message">> := Inner}) -> payload(Inner);
payload(#{<<"kind">> := Kind,<<"record">> := Packet})
        when (Kind=:= <<"river">> orelse Kind=:= <<"control">>),is_binary(Packet),byte_size(Packet)=<1090 ->
    try ba_cose:peek(Packet) of
        #{<<"topic">> := T,<<"value">> := V} -> topic(T,V);
        _ -> immediate
    catch _:_ -> immediate end;
payload(_) -> immediate.

new() -> #{report => queue:new(),repair => queue:new(),turn => report,timer => undefined,
           processed => 0,dropped => 0,expired => 0}.
put(Class,Work,S) ->
    B=maps:get(bulk,S,new()),Q=maps:get(Class,B),
    case queue:len(Q)<?LIMIT of
        true -> track(schedule(S#{bulk => B#{Class := queue:in({erlang:monotonic_time(millisecond),stamp(S),Work},Q)}}));
        false -> S#{bulk => B#{dropped := maps:get(dropped,B)+1}}
    end.
stamp(S) -> {maps:get(context,S,undefined),maps:get(envelope,S,undefined)}.
schedule(#{bulk := #{timer := undefined,report := R,repair := P}=B}=S) ->
    case queue:is_empty(R) andalso queue:is_empty(P) of
        true -> S;
        false -> S#{bulk := B#{timer := erlang:start_timer(?TICK_MS,self(),gossip_bulk)}}
    end;
schedule(S) -> S.
tick(Ref,#{bulk := #{timer := Ref}=B}=S) -> {ok,S#{bulk := B#{timer := undefined}}};
tick(_,S) -> {stale,S}.
take(#{bulk := #{turn := Turn}=B}=S) ->
    Other=case Turn of report -> repair;repair -> report end,
    Kind=case queue:is_empty(maps:get(Turn,B)) of true -> Other;false -> Turn end,
    case queue:out(maps:get(Kind,B)) of
        {empty,_} -> empty;
        {{value,{At,Stamp,Work}},Rest} ->
            Next=B#{Kind := Rest,turn := case Kind of report -> repair;repair -> report end},
            MaxAge=case Kind of report -> ?REPORT_AGE_MS;repair -> ?AGE_MS end,
            case erlang:monotonic_time(millisecond)-At>MaxAge orelse Stamp=/=stamp(S) of
                true -> {drop,track(S#{bulk := Next#{expired := maps:get(expired,Next)+1}})};
                false -> {work,Work,track(S#{bulk := Next#{processed := maps:get(processed,Next)+1}})}
            end
    end.
track(#{bulk := #{report := R,repair := P}}=S) ->
    put(waiting,queue:len(R)+queue:len(P)),S.

stats(S) ->
    B=maps:get(bulk,S,new()),
    (maps:with([processed,dropped,expired],B))#{report_waiting => queue:len(maps:get(report,B)),
        repair_waiting => queue:len(maps:get(repair,B)),per_queue_limit => ?LIMIT,max_age_ms => ?AGE_MS}.
