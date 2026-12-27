-module(ba_session_device_handler_speaker_tests).
-include_lib("eunit/include/eunit.hrl").
%% Without the audio automation Worker nothing subscribes or plays (e.g. an
%% CLI Device); the speaker must say so rather than look idle-but-ready.

speaker_without_worker_test() ->
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{state := unsupported,error := <<_/binary>>},ba_session_device_handler:no_worker_speaker())
    end),
    ?assertEqual(#{state => unsupported},ba_session_device_handler:no_worker_speaker()).

speaker_output_name_is_exposed_in_local_audio_test() ->
    Audio=#{speaker => #{state => running}},
    View=#{levels => #{speaker => #{output => #{name => <<"USB Speakers">>}}}},
    Result=ba_session_device_handler:app_audio(#{audio => Audio,audio_view => View}),
    ?assertEqual(<<"USB Speakers">>,maps:get(<<"output_name">>,maps:get(meter,maps:get(speaker,Result)))).

speaker_output_name_survives_stale_meter_test() ->
    Row=#{meter => #{<<"output_name">> => <<"USB Speakers">>,<<"peak_db">> => -20,<<"meter_age_ms">> => 1000}},
    Result=ba_session_device_handler:age_meter(Row,1),
    ?assertEqual(<<"USB Speakers">>,maps:get(<<"output_name">>,maps:get(meter,Result))).

%% The record of a round outlives it. Only a round that started while this
%% Device was here can be missed.
round_from_before_joining_is_not_missed_test() ->
    Round=binary:copy(<<"A">>,32),
    Began=fun(At) -> {noreply,S}=ba_calibration_results:handle_cast({began,Round,At},#{joined_ms => 1000}),S end,
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{heard := Round},Began(1000)),
        ?assertNot(is_map_key(heard,Began(999)))
    end).
