-module(ba_rating_tests).
-include_lib("eunit/include/eunit.hrl").

in(Own,Others,Response,Lag,Queue) -> #{delay => Own,others => Others,response => Response,lag => Lag,queue => Queue}.

a_Device_close_to_the_others_is_fast_test() ->
    ?assertEqual(#{speed => good,availability => good},ba_rating:rate(in(300,[250,300,350],1000,5,2))).

a_slow_listener_is_medium_then_poor_test() ->
    ?assertMatch(#{speed := medium},ba_rating:rate(in(700,[250,300,350],none,5,2))),
    ?assertMatch(#{speed := poor},ba_rating:rate(in(2500,[250,300,350],none,5,2))).

a_delay_above_the_Response_time_is_poor_even_beside_slow_others_test() ->
    ?assertMatch(#{speed := poor},ba_rating:rate(in(1200,[1200,1300],1000,5,2))).

no_delay_means_unknown_speed_and_a_lone_listener_is_judged_by_the_Response_time_test() ->
    ?assertMatch(#{speed := unknown},ba_rating:rate(in(none,[300],1000,5,2))),
    ?assertMatch(#{speed := good},ba_rating:rate(in(300,[],1000,5,2))),
    ?assertMatch(#{speed := poor},ba_rating:rate(in(1100,[],1000,5,2))).

availability_follows_the_worst_of_timer_lateness_and_queue_test() ->
    ?assertMatch(#{availability := good},ba_rating:rate(in(none,[],none,99,99))),
    ?assertMatch(#{availability := medium},ba_rating:rate(in(none,[],none,300,5))),
    ?assertMatch(#{availability := medium},ba_rating:rate(in(none,[],none,5,500))),
    ?assertMatch(#{availability := poor},ba_rating:rate(in(none,[],none,800,5))),
    ?assertMatch(#{availability := poor},ba_rating:rate(in(none,[],none,5,1000))).
