%% The graph Watch: a standing request (DESIGN section 4, open points 4 and 11). A Device answers
%% it until its lease ends and keeps nothing else; an asker renews its Watch while somebody keeps
%% asking. Every Device reports its graph each interval, and the asker keeps the newest report of
%% each where anybody can read it. The delay Watch is ba_delay_watch.
-module(swarm_watch).
-behaviour(gen_server).
-export([start_link/0,problems/1,problem/3,valid/1,watched/3,answer/4,ask/3,rows/1,renew/5]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([offset/3]).
-endif.
-define(MIN_MS,5000).
-define(MAX_MS,60000).
-define(LEASE_MS,60000).
-define(TICK_MS,1000).
-define(ASKERS,4).
-define(WITHIN_MS,2000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

valid(#{<<"interval_ms">> := I,<<"expires_ms">> := End}=V)
        when map_size(V)=:=2,is_integer(I),I>0,is_integer(End),End>0 -> ok;
valid(V) -> swarm_problem_watch:valid_notice(V).

problems(Budget) when is_integer(Budget),Budget>=1,Budget=<50 ->
    gen_server:call(swarm_session_scope:ref(?MODULE),{problems,Budget});
problems(_) -> {error,invalid_request}.
problem(Author,Id,Value) -> cast({problem,Author,Id,Value}).

watched(Asker,Id,Value) -> cast({watched,Asker,Id,Value}).
answer(Author,Id,N,Value) -> cast({answer,Author,Id,N,Value}).
cast(Message) -> gen_server:cast(swarm_session_scope:ref(?MODULE),Message).

%% Ask for reports for Lease ms more. The same Id comes back while a Watch of that interval runs.
ask(Interval,Lease,Session) -> gen_server:call(swarm_session_scope:ref(?MODULE),{ask,Interval,Lease,Session}).

%% What the Devices have reported for Id so far, [{Device,Report,AgeMs}]; the owner is not called.
rows(Id) ->
    case swarm_session_scope:table(?MODULE) of
        undefined -> [];
        Table -> Now=erlang:monotonic_time(millisecond),
                 [{Device,Report,Now-At} || [Device,Report,At] <- ets:match(Table,{{Id,'$1'},'$2','$3'})]
    end.

init([]) ->
    Table=swarm_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    erlang:send_after(?TICK_MS,self(),tick),
    {ok,#{table => Table,self => swarm_authentication:device_id(),held => #{},asking => #{},blocks => #{}}}.

%% ---- A Device holding a Watch ----
handle_cast({problem,Author,Id,V},S) ->
    {noreply,swarm_problem_watch:receive_report(Author,Id,V,erlang:system_time(millisecond),S)};
handle_cast({watched,Asker,Id,#{<<"expires_ms">> := Until}=Notice},
            #{self := Self,held := Held}=S) ->
    Key={Asker,Id},Now=erlang:system_time(millisecond),
    case Until>Now andalso (is_map_key(Key,Held) orelse map_size(Held)<?ASKERS) of
        true ->
            Interval=maps:get(<<"interval_ms">>,Notice,?MIN_MS),
            Every=min(max(Interval,?MIN_MS),?MAX_MS),
            %% A Watch still in Held has its timer running; its answers carry the new lease.
            [erlang:send_after(offset(Self,Every,Now),self(),{report,Key}) || not is_map_key(Key,Held)],
            Previous=maps:get(Key,Held,#{}),
            Entry=Previous#{until => Until,interval => Every,notice => Notice},
            {noreply,S#{held := Held#{Key => Entry}}};
        false -> {noreply,S}
    end;
%% ---- An asker receiving the blocks of a report ----
handle_cast({answer,Author,Id,N,#{<<"data">> := Data,<<"more">> := More}},
            #{table := Table,asking := Asking,blocks := Blocks}=S) when is_map_key(Id,Asking) ->
    Now=erlang:monotonic_time(millisecond),Key={Id,Author},
    {First,Seen}=case maps:find(Key,Blocks) of
        {ok,{F,Held}} when Now-F=<?WITHIN_MS -> {F,Held};
        _ -> {Now,#{}}
    end,
    Block=Seen#{N => {Data,More}},
    case swarm_collection:complete_report(Block,Author,maps:get(session,maps:get(Id,Asking))) of
        {ok,Report} -> ets:insert(Table,{Key,Report,Now}),{noreply,S#{blocks := maps:remove(Key,Blocks)}};
        _ -> {noreply,S#{blocks := Blocks#{Key => {First,Block}}}}
    end;
handle_cast(_,S) -> {noreply,S}.

handle_call({problems,Budget},_,S) ->
    {View,Next}=swarm_problem_watch:read(Budget,erlang:system_time(millisecond),S),
    {reply,{ok,View},Next};
handle_call({ask,Interval,Lease,Session},_,#{asking := Asking}=S) ->
    Now=erlang:system_time(millisecond),
    Every=min(max(Interval,?MIN_MS),?MAX_MS),
    Id=case [K || {K,#{interval := I}} <- maps:to_list(Asking),I=:=Every] of
        [Same|_] -> Same;
        [] -> swarm_hex:random(16)
    end,
    #{published := Published}=Entry=maps:get(Id,Asking,#{interval => Every,session => Session,published => undefined}),
    Granted=min(?LEASE_MS,Lease),
    Next=renew(<<"watch_graph:",Id/binary>>,#{<<"interval_ms">> => Every,<<"expires_ms">> => Now+Granted},Published,Now,Granted),
    {reply,Id,S#{asking := Asking#{Id => Entry#{published := Next}}}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_info({report,{Asker,Id}=Key},#{held := Held}=S) ->
    case maps:find(Key,Held) of
        {ok,#{until := Until,interval := Interval}=Entry} ->
            case erlang:system_time(millisecond)<Until of
                true ->
                    erlang:send_after(Interval,self(),{report,Key}),
                    case Entry of
                        #{notice := #{<<"problems_per_s">> := _}=Notice} ->
                            swarm_problem_watch:answer(Key,Notice),
                            {noreply,S};
                        _ -> swarm_collection:report(Asker,Id,monitor_graph,Until),{noreply,S}
                    end;
                false -> {noreply,S#{held := maps:remove(Key,Held)}}
            end;
        error -> {noreply,S}
    end;
handle_info({sampled,{Asker,Id}=Key,Until,Health,Details},#{held := Held}=S) ->
    case maps:find(Key,Held) of
        {ok,#{until := End,notice := #{<<"problems_per_s">> := _}}=Entry} when Until=<End ->
            case erlang:system_time(millisecond)<Until andalso swarm_device_config:allowed(inspect) of
                true ->
                    Seq=maps:get(seq,Entry,0)+1,
                    Value=#{<<"health">> => Health,<<"details">> => Details,
                            <<"seq">> => Seq,<<"expires_ms">> => Until},
                    swarm_gossip:observe(Asker,<<"collect_answer:",Id/binary>>,Value),
                    {noreply,S#{held := Held#{Key := Entry#{seq => Seq}}}};
                false -> {noreply,S}
            end;
        _ -> {noreply,S}
    end;
%% Once a second: nothing is kept after a lease.
handle_info(tick,S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    {noreply,sweep(S)};
handle_info(_,S) -> {noreply,S}.

%% Each Device reports at its own point of the interval, so the asker gets a steady stream, not a burst.
offset(Self,Interval,Now) -> (erlang:phash2(Self,Interval)-(Now rem Interval)+Interval) rem Interval.

%% A Watch is renewed when half the lease granted is gone, and only while asking goes on.
renew(Topic,Value,Published,Now,Granted) ->
    case Published=:=undefined orelse Published-Now<Granted div 2 of
        true -> swarm_gossip:promise(Topic,Value),Now+Granted;
        false -> Published
    end.

%% Watches that lapsed lose their rows, and blocks that never completed go.
sweep(#{table := Table,asking := Asking,blocks := Blocks}=S) ->
    Now=erlang:system_time(millisecond),Mono=erlang:monotonic_time(millisecond),
    Lapsed=[Id || {Id,#{published := P}} <- maps:to_list(Asking),P<Now],
    [ets:match_delete(Table,{{Id,'_'},'_','_'}) || Id <- Lapsed],
    Live=case S of #{sample := #{until := End}} when End=<Now -> maps:remove(sample,S);_ -> S end,
    Live#{asking := maps:without(Lapsed,Asking),
       blocks := maps:filter(fun({Id,_},{First,_}) -> Mono-First=<?WITHIN_MS andalso not lists:member(Id,Lapsed) end,Blocks)}.
