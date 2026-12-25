-module(ba_session_device_handler_speaker_tests).
-include_lib("eunit/include/eunit.hrl").
%% Without the audio automation Worker nothing subscribes or plays (e.g. an
%% CLI Device); the speaker must say so rather than look idle-but-ready.

speaker_without_worker_test() ->
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{state := unsupported,error := <<_/binary>>},ba_session_device_handler:no_worker_speaker())
    end),
    ?assertEqual(#{state => unsupported},ba_session_device_handler:no_worker_speaker()).

%% The record of a round outlives it. Only a round that started while this
%% Device was here can be missed.
round_from_before_joining_is_not_missed_test() ->
    Round=binary:copy(<<"A">>,32),
    Began=fun(At) -> {noreply,S}=ba_calibration_results:handle_cast({began,Round,At},#{joined_ms => 1000}),S end,
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{heard := Round},Began(1000)),
        ?assertNot(is_map_key(heard,Began(999)))
    end).
