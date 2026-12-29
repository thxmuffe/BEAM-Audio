-module(swarm_peer_metrics_tests).
-include_lib("eunit/include/eunit.hrl").

snapshot_samples_current_evidence_test() ->
    G=ets:new(swarm_gossip,[named_table,set]),
    D=ets:new(swarm_direct_path,[named_table,set]),
    try
        ets:insert(D,[{a,self()},{{neighbour,a},true},{{route,a},local,erlang:monotonic_time(millisecond)}]),
        Snapshot=swarm_group:snapshot(swarm:neighbours(swarm:current())),
        [Before]=swarm_peer_metrics:sample(Snapshot),
        ?assertMatch(#{peer := a,route := local,availability := unknown,status := unknown},Before),
        ets:delete_all_objects(D),
        ets:insert(G,{{a,a,<<"rating">>},#{received_ms => erlang:monotonic_time(millisecond),value => #{<<"availability">> => 2}}}),
        [After]=swarm_peer_metrics:sample(Snapshot),
        ?assertMatch(#{peer := a,route := unknown,availability := busy},After),
        ?assertNot(swarm_topology:defer(Before)),
        ?assert(swarm_topology:defer(After))
    after ets:delete(G),ets:delete(D) end.

rank_preserves_ties_and_all_candidates_test() ->
    Quiet=#{peer => c,status => unknown},
    Miss=#{peer => b,status => timeout,timeouts => 1},
    Slow=#{peer => a,status => timeout,timeouts => 2,miss_ages_ms => [0,100]},
    Back=Slow#{peer := d,status := answered},
    ?assertEqual([Quiet,Miss,Back,Slow],
        swarm_topology:rank([Slow,Quiet,Miss,Back],fun swarm_topology:defer/1)),
    ?assertEqual([Slow],swarm_topology:rank([Slow],fun swarm_topology:defer/1)).

decay_and_recovery_test() ->
    G=ets:new(swarm_gossip,[named_table,set]),
    try
        Now=erlang:monotonic_time(millisecond),
        Misses=fun(Ages) ->
            ets:insert(G,{{health,a},[{Now-A,timeout} || A <- Ages]}),
            swarm_topology:defer(swarm_peer_metrics:get(a))
        end,
        ?assertNot(Misses([0])),
        ?assert(Misses([0,5000])),
        ?assertNot(Misses([20000,21000])),
        ?assert(Misses([20000,21000,22000])),
        swarm_neighbour_health:observe(a,5),
        swarm_neighbour_health:observe(a,timeout),
        ?assertNot(swarm_topology:defer(swarm_peer_metrics:get(a))),
        ?assertNot(Misses([60000,60001])),
        ?assertMatch(#{status := unknown},swarm_peer_metrics:get(a))
    after ets:delete(G) end.

independent_freshness_test() ->
    Row=#{route => local,availability => busy,heard_ms_ago => 0},
    ?assertNot(swarm_topology:defer(Row)),
    ?assertNot(swarm_topology:local(Row)),
    ?assert(swarm_topology:defer(Row#{availability_ms_ago => 29999})),
    ?assertNot(swarm_topology:defer(Row#{availability_ms_ago => 30000})),
    ?assert(swarm_topology:local(Row#{route_ms_ago => 59999})),
    ?assertNot(swarm_topology:local(Row#{route_ms_ago => 60000})).
