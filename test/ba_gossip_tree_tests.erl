-module(ba_gossip_tree_tests).
-include_lib("eunit/include/eunit.hrl").

everyone_starts_eager_test() ->
    ?assertEqual([],ba_gossip_tree:lazy(a,ba_gossip_tree:new())).

prune_and_graft_are_per_author_test() ->
    T=ba_gossip_tree:prune(a,p,ba_gossip_tree:prune(a,q,ba_gossip_tree:prune(b,p,ba_gossip_tree:new()))),
    ?assertEqual([p,q],ba_gossip_tree:lazy(a,T)),
    ?assertEqual([p],ba_gossip_tree:lazy(b,T)),
    G=ba_gossip_tree:graft(a,p,T),
    ?assertEqual([q],ba_gossip_tree:lazy(a,G)),
    ?assertEqual([p],ba_gossip_tree:lazy(b,G)),
    ?assertEqual(ba_gossip_tree:new(),ba_gossip_tree:graft(b,p,ba_gossip_tree:graft(a,q,ba_gossip_tree:graft(a,p,T)))).

a_departed_neighbour_is_lazy_for_nobody_test() ->
    T=ba_gossip_tree:prune(a,p,ba_gossip_tree:prune(a,q,ba_gossip_tree:prune(b,p,ba_gossip_tree:new()))),
    D=ba_gossip_tree:drop(p,T),
    ?assertEqual([q],ba_gossip_tree:lazy(a,D)),
    ?assertEqual([],ba_gossip_tree:lazy(b,D)).

too_many_authors_start_over_eager_test() ->
    Full=lists:foldl(fun(N,T) -> ba_gossip_tree:prune(N,p,T) end,ba_gossip_tree:new(),lists:seq(1,256)),
    ?assertEqual([p],ba_gossip_tree:lazy(1,Full)),
    Next=ba_gossip_tree:prune(new_author,q,Full),
    ?assertEqual([],ba_gossip_tree:lazy(1,Next)),
    ?assertEqual([q],ba_gossip_tree:lazy(new_author,Next)).
