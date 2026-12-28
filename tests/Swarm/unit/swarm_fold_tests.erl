-module(swarm_fold_tests).
-include_lib("eunit/include/eunit.hrl").

a_batch_is_a_summary_of_one_listener_test() ->
    ?assertEqual(#{listeners => 1,slowest => 250,oldest => 9,newest => 9,count => 4,sum => 1000,depth => 0},swarm_fold:batch(4,1000,9)).

merging_keeps_the_slowest_the_oldest_and_the_totals_test() ->
    A=swarm_fold:batch(2,1000,10),B=swarm_fold:batch(1,900,30),C=swarm_fold:batch(4,400,20),
    ?assertEqual(#{listeners => 3,slowest => 900,oldest => 10,newest => 30,count => 7,sum => 2300,depth => 0},swarm_fold:merge([A,B,C])),
    ?assertMatch(#{depth := 3},swarm_fold:merge([swarm_fold:up(swarm_fold:up(swarm_fold:up(A))),B])),
    %% Order and grouping do not matter: a Device may merge children in any order.
    ?assertEqual(swarm_fold:merge([A,B,C]),swarm_fold:merge([swarm_fold:merge([C,A]),B])).

only_a_whole_summary_crosses_the_wire_test() ->
    S=swarm_fold:merge([swarm_fold:batch(2,1000,10),swarm_fold:batch(1,900,30)]),
    ?assertEqual(S,swarm_fold:from_wire(swarm_fold:to_wire(S))),
    Wire=swarm_fold:to_wire(S),
    [?assertError(_,swarm_fold:from_wire(Bad)) || Bad <- [Wire#{<<"extra">> => 1},Wire#{<<"listeners">> => 0},
        Wire#{<<"sum">> => -1},Wire#{<<"slowest">> => 1.5},maps:remove(<<"count">>,Wire),Wire#{<<"newest">> => 1,<<"oldest">> => 2}]].
