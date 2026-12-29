-module(swarm_gossip_work_tests).
-include_lib("eunit/include/eunit.hrl").

classification_keeps_controls_and_timing_immediate_test() ->
    ?assertEqual(report,swarm_gossip_work:cast({make,self,<<"collect_request:ID">>,#{}})),
    ?assertEqual(report,swarm_gossip_work:cast({make,<<"peer">>,<<"answer:ID:0">>,#{}})),
    ?assertEqual(report,swarm_gossip_work:cast({direct,<<"peer">>,<<"answer:ID:0">>,#{}})),
    ?assertEqual(report,swarm_gossip_work:cast({make,<<"peer">>,<<"request:ID">>,#{<<"read">> => <<"levels">>}})),
    [?assertEqual(immediate,swarm_gossip_work:cast({make,self,T,#{}})) ||
        T <- [<<"path">>,<<"name">>,<<"volume">>,<<"off_air">>]],
    ?assertEqual(immediate,swarm_gossip_work:payload(#{<<"kind">> => <<"fold">>})),
    ?assertEqual(repair,swarm_gossip_work:payload(#{<<"kind">> => <<"digest">>})).

bounded_queues_and_fair_service_test() ->
    #{per_queue_limit := Limit}=swarm_gossip_work:stats(#{}),Left=Limit-1,
    S=lists:foldl(fun(N,A) -> swarm_gossip_work:put(report,N,A) end,#{},lists:seq(1,Limit+72)),
    ?assertMatch(#{report_waiting := Limit,dropped := 72},swarm_gossip_work:stats(S)),
    B=swarm_gossip_work:put(repair,repair_work,S),
    {work,1,C}=swarm_gossip_work:take(B),
    {work,repair_work,D}=swarm_gossip_work:take(C),
    ?assertMatch(#{report_waiting := Left,repair_waiting := 0,processed := 2},swarm_gossip_work:stats(D)),
    cancel_tick(D).

context_change_discards_old_work_test() ->
    S=swarm_gossip_work:put(report,old,#{context => first}),
    {drop,N}=swarm_gossip_work:take(S#{context := second}),
    ?assertMatch(#{expired := 1,processed := 0},swarm_gossip_work:stats(N)),cancel_tick(N).

stale_work_is_discarded_test() ->
    S=swarm_gossip_work:put(report,old,#{}),
    #{bulk := B}=S,
    Q=queue:from_list([{erlang:monotonic_time(millisecond)-3000,{undefined,undefined},old}]),
    {drop,N}=swarm_gossip_work:take(S#{bulk := B#{report := Q}}),
    ?assertMatch(#{expired := 1},swarm_gossip_work:stats(N)),cancel_tick(N).

only_one_timer_and_stale_ticks_are_ignored_test() ->
    A=swarm_gossip_work:put(report,a,#{}),#{bulk := #{timer := Ref}}=A,
    B=swarm_gossip_work:put(report,b,A),
    ?assertMatch(#{bulk := #{timer := Ref}},B),
    ?assertEqual({stale,B},swarm_gossip_work:tick(make_ref(),B)),cancel_tick(B).

critical_cast_is_handled_while_bulk_waits_test() ->
    S=swarm_gossip_work:put(report,waiting,#{context => ready}),
    {noreply,Next}=swarm_gossip_server:handle_cast(unknown_control,S),
    ?assertMatch(#{report_waiting := 1,processed := 0},swarm_gossip_work:stats(Next)),cancel_tick(Next).

peek_is_only_a_scheduling_hint_test() ->
    %% Invalid/oversized frames still go through the ordinary reject path.
    ?assertEqual(immediate,swarm_gossip_work:payload(#{<<"kind">> => <<"control">>,<<"record">> => <<"invalid">>})),
    ?assertEqual(immediate,swarm_gossip_work:payload(#{<<"kind">> => <<"control">>,<<"record">> => binary:copy(<<0>>,1091)})).

cancel_tick(#{bulk := #{timer := Ref}}) when is_reference(Ref) -> erlang:cancel_timer(Ref),ok;
cancel_tick(_) -> ok.

scheduler_counters_survive_graph_wire_validation_test() ->
    Id=binary:copy(<<"A">>,64),Session=binary:copy(<<"B">>,32),
    Metrics=#{<<"processed">> => 8,<<"dropped">> => 2,<<"expired">> => 1,
              <<"report_waiting">> => 4,<<"repair_waiting">> => 3,
              <<"per_queue_limit">> => 128,<<"max_age_ms">> => 2000},
    Report=#{<<"device">> => Id,<<"session">> => Session,<<"at_us">> => 1,
             <<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],
             <<"errors">> => [],<<"gossip_scheduling">> => Metrics},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Report),Id,Session),
    ?assertEqual(Metrics,maps:get(<<"gossip_scheduling">>,Decoded)).

synchronization_status_survives_graph_wire_validation_test() ->
    Id=binary:copy(<<"A">>,64),Session=binary:copy(<<"B">>,32),
    Status=#{<<"peers">> => [#{<<"peer">> => Id,<<"status">> => <<"repairing">>,
        <<"local_records">> => 10,<<"last_compared_ms">> => 1000,<<"next_retry_ms">> => 2000}],<<"omitted">> => 0},
    Report=#{<<"device">> => Id,<<"session">> => Session,<<"at_us">> => 1,
        <<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],
        <<"errors">> => [],<<"gossip_synchronization">> => Status},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Report),Id,Session),
    ?assertEqual(Status,maps:get(<<"gossip_synchronization">>,Decoded)).

neighbour_queue_limit_test() ->
    Flood={incoming,udp,a,data},Quiet={incoming,udp,b,data},
    S=lists:foldl(fun(_,Acc) -> swarm_gossip_work:put(report,Flood,Acc) end,#{},lists:seq(1,900)),
    Next=swarm_gossip_work:put(repair,Flood,swarm_gossip_work:put(report,Quiet,S)),
    ?assertMatch(#{report_waiting := 801,repair_waiting := 1,dropped := 100},swarm_gossip_work:stats(Next)),
    {work,Flood,A}=swarm_gossip_work:take(Next),
    {work,Flood,B}=swarm_gossip_work:take(A),
    C=lists:foldl(fun(_,Acc) -> {work,Flood,D}=swarm_gossip_work:take(Acc),D end,B,lists:seq(1,799)),
    {work,Quiet,Done}=swarm_gossip_work:take(C),
    ?assertEqual(#{},maps:get(queued,maps:get(bulk,Done))),
    cancel_tick(Done).

request_limit_test() ->
    S=lists:foldl(fun(_,Acc) -> {ok,Next}=swarm_gossip_work:request(a,request,Acc),Next end,
                  #{},lists:seq(1,32)),
    {drop,Limited}=swarm_gossip_work:request(a,collect_request,S),
    ?assertMatch(#{dropped := 1},swarm_gossip_work:stats(Limited)),
    ?assertEqual({ok,Limited},swarm_gossip_work:request(a,answer,Limited)),
    ?assertMatch({ok,_},swarm_gossip_work:request(b,watch_graph,Limited)).

datagram_refill_test() ->
    Empty=lists:foldl(fun(_,B) -> {ok,Next}=swarm_rate_limit:take(datagram,B,-100),Next end,
                      undefined,lists:seq(1,400)),
    ?assertEqual(drop,swarm_rate_limit:take(datagram,Empty,-99)),
    ?assertMatch({ok,_},swarm_rate_limit:take(datagram,Empty,-98)),
    ?assertEqual({ok,{900,399000}},swarm_rate_limit:take(datagram,Empty,900)).
