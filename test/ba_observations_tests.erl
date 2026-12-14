-module(ba_observations_tests).
-include_lib("eunit/include/eunit.hrl").

close(A,B) -> ?assert(abs(A-B)<1.0e-9).

each_author_counts_once_with_its_newest_revision_test() ->
    O1=ba_observations:put(a,40,1,0,ba_observations:new(16)),
    O2=ba_observations:put(a,60,2,0,O1),
    %% The same or an older revision, by another route, changes nothing.
    ?assertEqual(O2,ba_observations:put(a,99,2,0,O2)),
    ?assertEqual(O2,ba_observations:put(a,99,1,0,O2)),
    #{authors := 1,mean := Mean}=ba_observations:aggregate(O2,1000,0),
    close(60,Mean).

batches_weigh_by_their_size_test() ->
    O=ba_observations:put(b,{3,210},1,0,ba_observations:put(a,{1,30},1,0,ba_observations:new(16))),
    #{count := C,sum := S,mean := Mean}=ba_observations:aggregate(O,1000,0),
    close(4,C),close(240,S),close(60,Mean).

an_observation_one_half_life_old_counts_half_test() ->
    O=ba_observations:put(old,0,1,0,ba_observations:put(new,100,1,1000,ba_observations:new(16))),
    #{weight := W,mean := Mean}=ba_observations:aggregate(O,1000,1000),
    close(1.5,W),
    %% (1 x 100 + 0.5 x 0) / 1.5
    close(100/1.5,Mean).

answers_give_the_weighted_share_of_yes_test() ->
    O=lists:foldl(fun({A,V},Acc) -> ba_observations:put(A,V,1,0,Acc) end,ba_observations:new(16),
        [{a,false},{b,false},{c,true},{d,false}]),
    #{mean := Share,authors := 4}=ba_observations:aggregate(O,1000,0),
    close(0.25,Share).

two_half_lives_show_a_trend_test() ->
    %% Two old reports and three new ones: the short half-life weighs the new ones.
    O=lists:foldl(fun({A,At},Acc) -> ba_observations:put(A,true,1,At,Acc) end,ba_observations:new(16),
        [{a,0},{b,0},{c,9000},{d,9500},{e,10000}]),
    #{weight := Short}=ba_observations:aggregate(O,500,10000),
    #{weight := Long}=ba_observations:aggregate(O,20000,10000),
    ?assert(Short/3 > 0.5),
    ?assert(Short/5 < Long/5).

the_limit_keeps_the_most_recent_authors_test() ->
    O=lists:foldl(fun(N,Acc) -> ba_observations:put(N,N,1,N,Acc) end,ba_observations:new(3),lists:seq(1,5)),
    ?assertEqual([3,4,5],lists:sort(ba_observations:authors(O))).

prune_forgets_what_no_longer_weighs_test() ->
    O=ba_observations:put(new,1,1,10000,ba_observations:put(old,1,1,0,ba_observations:new(16))),
    ?assertEqual([new],ba_observations:authors(ba_observations:prune(O,1000,10000,0.01))),
    ?assertEqual(undefined,maps:get(mean,ba_observations:aggregate(ba_observations:new(4),1000,0))).

a_summary_stands_for_its_listeners_and_keeps_the_slowest_and_oldest_test() ->
    O0=ba_observations:put(<<"a">>,{2,1000},100,100,ba_observations:new(infinity)),
    Summary=ba_fold:merge([ba_fold:batch(1,300,90),ba_fold:batch(1,900,95),ba_fold:batch(2,600,98)]),
    O1=ba_observations:fold({fold,<<"child">>},Summary,2000,O0),
    ?assertEqual(4,ba_observations:listeners(O1)),
    %% The slowest listener below the neighbour counts, not the average of them.
    ?assertEqual({900,100},ba_observations:slowest(O1,0)),
    %% An older summary does not replace a newer one.
    ?assertEqual(O1,ba_observations:fold({fold,<<"child">>},ba_fold:batch(1,50,10),0,O1)),
    %% Slack lets a summary that travelled count as fresh a little longer, and no longer.
    ?assertMatch({900,98},ba_observations:slowest(O1,98+2000)),
    ?assertEqual(undefined,ba_observations:slowest(O1,98+2001)),
    Only=ba_observations:fold({fold,<<"child">>},Summary,2000,ba_observations:new(infinity)),
    ?assert(ba_observations:all_fresh(Only,90+2000)),
    ?assertNot(ba_observations:all_fresh(Only,90+2001)),
    ?assertNot(ba_observations:all_fresh(O1,101)).
