-module(swarm_gossip_tree_tests).
-include_lib("eunit/include/eunit.hrl").

everyone_starts_eager_test() ->
    ?assertEqual([],swarm_gossip_tree:lazy(a,swarm_gossip_tree:new())).

prune_and_graft_are_per_author_test() ->
    T=swarm_gossip_tree:prune(a,p,swarm_gossip_tree:prune(a,q,swarm_gossip_tree:prune(b,p,swarm_gossip_tree:new()))),
    ?assertEqual([p,q],swarm_gossip_tree:lazy(a,T)),
    ?assertEqual([p],swarm_gossip_tree:lazy(b,T)),
    G=swarm_gossip_tree:graft(a,p,T),
    ?assertEqual([q],swarm_gossip_tree:lazy(a,G)),
    ?assertEqual([p],swarm_gossip_tree:lazy(b,G)),
    ?assertEqual(swarm_gossip_tree:new(),swarm_gossip_tree:graft(b,p,swarm_gossip_tree:graft(a,q,swarm_gossip_tree:graft(a,p,T)))).

a_departed_neighbour_is_lazy_for_nobody_test() ->
    T=swarm_gossip_tree:prune(a,p,swarm_gossip_tree:prune(a,q,swarm_gossip_tree:prune(b,p,swarm_gossip_tree:new()))),
    D=swarm_gossip_tree:drop(p,T),
    ?assertEqual([q],swarm_gossip_tree:lazy(a,D)),
    ?assertEqual([],swarm_gossip_tree:lazy(b,D)).

full_tree_only_forgets_one_author_test() ->
    Full=lists:foldl(fun(N,T) -> swarm_gossip_tree:prune(N,p,T) end,swarm_gossip_tree:new(),lists:seq(1,256)),
    ?assertEqual([p],swarm_gossip_tree:lazy(1,Full)),
    Next=swarm_gossip_tree:prune(new_author,q,Full),
    ?assertEqual(256,map_size(Next)),
    ?assertEqual(255,length([N || N <- maps:keys(Full),swarm_gossip_tree:lazy(N,Next)=:=[p]])),
    ?assertEqual([q],swarm_gossip_tree:lazy(new_author,Next)).

%% A Device always gets records about itself in full: a banned Device cannot ask
%% for its ban, because nobody answers it and its paths close.
the_subject_of_a_record_gets_it_in_full_test() ->
    Ban=swarm_gossip_record:topic(<<"ban">>),
    Tree=swarm_gossip_tree:prune(a,p,swarm_gossip_tree:prune(a,q,swarm_gossip_tree:new())),
    Record=swarm_gossip_record:new(a,q,<<"ban">>,#{<<"banned">> => true},1),
    ?assertEqual([p],swarm_gossip_river:lazy(Ban,Record,[p,q,r],Tree)),
    ?assertEqual([p,q],swarm_gossip_river:lazy(Ban,Record#{subject := session},[p,q,r],Tree)).
