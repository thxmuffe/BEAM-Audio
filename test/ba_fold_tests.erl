-module(ba_fold_tests).
-include_lib("eunit/include/eunit.hrl").

a_batch_is_a_summary_of_one_listener_test() ->
    ?assertEqual(#{listeners => 1,slowest => 250,oldest => 9,newest => 9,count => 4,sum => 1000,depth => 0},ba_fold:batch(4,1000,9)).

merging_keeps_the_slowest_the_oldest_and_the_totals_test() ->
    A=ba_fold:batch(2,1000,10),B=ba_fold:batch(1,900,30),C=ba_fold:batch(4,400,20),
    ?assertEqual(#{listeners => 3,slowest => 900,oldest => 10,newest => 30,count => 7,sum => 2300,depth => 0},ba_fold:merge([A,B,C])),
    ?assertMatch(#{depth := 3},ba_fold:merge([ba_fold:up(ba_fold:up(ba_fold:up(A))),B])),
    %% Order and grouping do not matter: a Device may merge children in any order.
    ?assertEqual(ba_fold:merge([A,B,C]),ba_fold:merge([ba_fold:merge([C,A]),B])).

only_a_whole_summary_crosses_the_wire_test() ->
    S=ba_fold:merge([ba_fold:batch(2,1000,10),ba_fold:batch(1,900,30)]),
    ?assertEqual(S,ba_fold:from_wire(ba_fold:to_wire(S))),
    Wire=ba_fold:to_wire(S),
    [?assertError(_,ba_fold:from_wire(Bad)) || Bad <- [Wire#{<<"extra">> => 1},Wire#{<<"listeners">> => 0},
        Wire#{<<"sum">> => -1},Wire#{<<"slowest">> => 1.5},maps:remove(<<"count">>,Wire),Wire#{<<"newest">> => 1,<<"oldest">> => 2}]].
