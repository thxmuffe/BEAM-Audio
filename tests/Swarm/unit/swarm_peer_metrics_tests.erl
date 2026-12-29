-module(swarm_peer_metrics_tests).
-include_lib("eunit/include/eunit.hrl").

snapshot_samples_current_evidence_test() ->
    G=ets:new(swarm_gossip,[named_table,set]),
    D=ets:new(swarm_direct_path,[named_table,set]),
    try
        ets:insert(D,[{a,self()},{{neighbour,a},true},{{route,a},local}]),
        Snapshot=swarm_group:snapshot(swarm:neighbours(swarm:current())),
        [Before]=swarm_peer_metrics:sample(Snapshot),
        ?assertMatch(#{peer := a,route := local,availability := unknown,status := unknown},Before),
        ets:delete_all_objects(D),
        ets:insert(G,{{a,a,<<"rating">>},#{value => #{<<"availability">> => 2}}}),
        [After]=swarm_peer_metrics:sample(Snapshot),
        ?assertMatch(#{peer := a,route := unknown,availability := busy},After),
        ?assertNot(swarm_topology:defer(Before)),
        ?assert(swarm_topology:defer(After))
    after ets:delete(G),ets:delete(D) end.

rank_preserves_ties_and_all_candidates_test() ->
    Quiet=#{peer => c,status => unknown},
    Miss=#{peer => b,status => timeout,timeouts => 1},
    Slow=#{peer => a,status => timeout,timeouts => 2},
    Back=Slow#{peer := d,status := answered},
    ?assertEqual([Quiet,Miss,Back,Slow],
        swarm_topology:rank([Slow,Quiet,Miss,Back],fun swarm_topology:defer/1)),
    ?assertEqual([Slow],swarm_topology:rank([Slow],fun swarm_topology:defer/1)).
