-module(ba_session_device_handler_speaker_tests).
-include_lib("eunit/include/eunit.hrl").
%% Without the audio automation Worker nothing subscribes or plays (e.g. an
%% CLI Device); the speaker must say so rather than look idle-but-ready.

speaker_without_worker_test() ->
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{state := unsupported,error := <<_/binary>>},ba_session_device_handler:no_worker_speaker())
    end),
    ?assertEqual(#{state => unsupported},ba_session_device_handler:no_worker_speaker()).

%% A volume request outlives its round. Only a round that started while this
%% Device was here can be missed; the volume is followed either way.
round_from_before_joining_is_not_missed_test() ->
    Round=binary:copy(<<"A">>,32),
    Ask=fun(At) ->
        {noreply,S}=ba_session_device_handler:handle_cast(
            {calibration_volume,<<"starter">>,#{<<"round">> => Round,<<"volume">> => 31},At},#{joined_ms => 1000}),
        receive {follow_volume,Round} -> ok after 0 -> error(volume_not_followed) end,
        S
    end,
    %% Only a Device that takes part in calibration follows the volume.
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{calibration_heard := Round,volume_request := #{volume := 31}},Ask(1000)),
        Before=Ask(999),
        ?assertMatch(#{volume_request := #{volume := 31}},Before),
        ?assertNot(is_map_key(calibration_heard,Before))
    end).
