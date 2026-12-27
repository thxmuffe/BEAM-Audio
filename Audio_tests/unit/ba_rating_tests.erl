-module(ba_rating_tests).
-include_lib("eunit/include/eunit.hrl").

in(Own,Others,Response,Lag,Queue) -> #{delay => Own,others => Others,response => Response,lag => Lag,queue => Queue}.

a_Device_close_to_the_others_is_quick_and_free_test() ->
    ?assertEqual(#{delay => quick,availability => free},ba_rating:rate(in(300,[250,300,350],1000,5,2))).

a_slow_listener_is_average_then_slow_test() ->
    ?assertMatch(#{delay := average},ba_rating:rate(in(700,[250,300,350],none,5,2))),
    ?assertMatch(#{delay := slow},ba_rating:rate(in(2500,[250,300,350],none,5,2))).

a_delay_above_the_Response_time_is_slow_even_beside_slow_others_test() ->
    ?assertMatch(#{delay := slow},ba_rating:rate(in(1200,[1200,1300],1000,5,2))).

no_delay_means_unknown_and_a_lone_listener_is_judged_by_the_Response_time_test() ->
    ?assertMatch(#{delay := unknown},ba_rating:rate(in(none,[300],1000,5,2))),
    ?assertMatch(#{delay := quick},ba_rating:rate(in(300,[],1000,5,2))),
    ?assertMatch(#{delay := slow},ba_rating:rate(in(1100,[],1000,5,2))).

availability_follows_the_worst_of_timer_lateness_and_queue_test() ->
    ?assertMatch(#{availability := free},ba_rating:rate(in(none,[],none,99,99))),
    ?assertMatch(#{availability := working},ba_rating:rate(in(none,[],none,300,5))),
    ?assertMatch(#{availability := working},ba_rating:rate(in(none,[],none,5,500))),
    ?assertMatch(#{availability := busy},ba_rating:rate(in(none,[],none,800,5))),
    ?assertMatch(#{availability := busy},ba_rating:rate(in(none,[],none,5,1000))).

a_rating_is_sent_as_the_position_of_its_words_test() ->
    ?assertEqual(#{<<"availability">> => 0,<<"delay">> => 1},ba_rating:wire(#{delay => average,availability => free})),
    ?assertEqual(#{<<"availability">> => 2},ba_rating:wire(#{delay => unknown,availability => busy})),
    ?assertEqual(#{delay => slow,availability => working},ba_rating:words(#{<<"availability">> => 1,<<"delay">> => 2})),
    ?assertEqual(#{availability => free},ba_rating:words(#{<<"availability">> => 0})).

only_known_positions_are_valid_test() ->
    ?assert(ba_rating:valid(#{<<"availability">> => 2,<<"delay">> => 0})),
    ?assert(ba_rating:valid(#{<<"availability">> => 0})),
    [?assertNot(ba_rating:valid(Bad)) || Bad <- [#{},#{<<"delay">> => 0},#{<<"availability">> => 3},
        #{<<"availability">> => 0,<<"delay">> => -1},#{<<"availability">> => 0,<<"other">> => 0},
        #{<<"availability">> => <<"free">>},not_a_map]].
