-module(ba_calibration_player_tests).
-include_lib("eunit/include/eunit.hrl").

%% Only a Device with a real speaker says anything about calibration.
who_can_play_test() ->
    ?assert(ba_calibration_player:can_play({unix,darwin},false,device)),
    ?assert(ba_calibration_player:can_play({win32,nt},false,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},true,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},false,null)),
    ?assertNot(ba_calibration_player:can_play({unix,linux},false,device)).

%% A playback-only build never requests the microphone, even with full consent.
playback_role_test() ->
    ?assertEqual(skip,ba_session_calibration:role(player,skip)),
    ?assertEqual(speaker,ba_session_calibration:role(player,measure)),
    ?assertEqual(speaker,ba_session_calibration:role(player,speaker)),
    ?assertEqual(measure,ba_session_calibration:role(controller,measure)).

without_controller_test() ->
    ?assertMatch({error,<<_/binary>>},ba_calibration:request({start,<<"self">>})),
    ?assertMatch({error,_},ba_calibration:request({place,#{}})),
    Id= <<"round">>, A= <<"peer">>,
    Plan=#{<<"start_ms">> => 1234},
    true=register(ba_local_calibration,self()),
    try
        ba_calibration:event({record,A,Id,#{<<"ready_ms">> => 1}}),
        ba_calibration:event({record,A,Id,Plan}),
        receive {round,Id,A,Value} -> ?assertEqual(Plan,Value)
        after 100 -> error(missing_plan) end
    after unregister(ba_local_calibration) end.

controller_events_test() ->
    Event={record,<<"peer">>,<<"round">>,#{<<"ready_ms">> => 1}},
    true=register(ba_calibration,self()),
    try
        ba_calibration:event(Event),
        receive {'$gen_cast',Event} -> ok after 100 -> error(missing_record) end
    after unregister(ba_calibration) end.
