-module(ba_audio_diagnostics_tests).
-include_lib("eunit/include/eunit.hrl").
projection_exposes_existing_failures_without_payloads_test() ->
    ba_test_consent:with(#{inspect => true},fun() ->
    Transport=#{role => receiver,open => true,received => 20,rejected => 2,private => <<"SECRET">>,
        diagnostics => #{counts => #{invalid_timing => 2}}},
    Audio=#{rejected => 1,publications => 0,
        subscriptions => #{a => #{transport => Transport,pcm => <<"SECRET">>}},
        diagnostics => #{counts => #{stale_media_signal => 3},last_error => stale_media_signal}},
    Clock=#{state => synchronized,remaining_correction_ns => -1000,source => ntp,steps => 1,
        utc_time_ns => 1794257201412688917,offset_policy => #{offset_ms => 1000,ready => true,measured_ms => 180}},
    D=ba_audio_diagnostics:snapshot(Audio,Clock),
    ?assertEqual(ok,ba_audio_diagnostics:validate(D)),
    ?assertEqual(3,maps:get(<<"receiver.failure.stale_media_signal">>,D)),
    ?assertEqual(<<"stale_media_signal">>,maps:get(<<"receiver.last_error">>,D)),
    ?assertEqual(2,maps:get(<<"transport.failure.invalid_timing">>,D)),
    ?assertEqual(20,maps:get(<<"transport.received">>,D)),
    ?assertEqual(<<"ntp">>,maps:get(<<"clock.source">>,D)),
    ?assertEqual(180,maps:get(<<"clock.measured_ms">>,D)),
    ?assertEqual(-1000,maps:get(<<"clock.remaining_correction_ns">>,D)),
    ?assertEqual(<<"synchronized">>,maps:get(<<"clock.state">>,D)),
    ?assertEqual(nomatch,binary:match(iolist_to_binary(json:encode(D)),<<"SECRET">>)),
    ?assertNot(maps:is_key(<<"clock.utc_time_ns">>,D))
    end).

subscription_intent_does_not_imply_open_media_test() ->
    ba_test_consent:with(#{inspect => true},fun() ->
    Subs=#{waiting => #{state => waiting_for_source,transport => #{}},
        opening => #{state => opening,transport => #{role => receiver,open => false}},
        unresponsive => #{state => active,transport => #{error => unavailable}},
        receiving => #{state => active,mix_ready => true,transport => #{role => receiver,open => true}}},
    D=ba_audio_diagnostics:snapshot(#{subscriptions => Subs,suspended => false},#{}),
    ?assertEqual(ok,ba_audio_diagnostics:validate(D)),
    ?assertEqual(4,maps:get(<<"receiver.subscriptions">>,D)),
    ?assertEqual(3,maps:get(<<"transport.media">>,D)),
    ?assertEqual(1,maps:get(<<"transport.open">>,D)),
    ?assertEqual(2,maps:get(<<"receiver.active_subscriptions">>,D)),
    ?assertEqual(1,maps:get(<<"receiver.mix_ready_subscriptions">>,D)),
    ?assertEqual(false,maps:get(<<"receiver.suspended">>,D))
    end).

wire_rejects_unbounded_or_nested_diagnostics_test() ->
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"transport.received">> => #{pcm => <<"audio">>}})),
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"transport.received">> => 9007199254740992})),
    %% Mixing and output are native; their retired Erlang fields are not accepted.
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"mixer.dropped">> => 1})),
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"output.completed_frames">> => 1})),
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"secret">> => <<"private">>})),
    ?assertException(error,_,ba_audio_diagnostics:validate(#{<<"clock.state">> => <<27,"[2J">>})).

%% Inspection follows its own consent; without it no work is done and no
%% stale levels are reported.
inspect_consent_gates_inspection_test() ->
        ?assertEqual(#{<<"diagnostics.meters">> => false,<<"diagnostics.analysis">> => false},
            ba_audio_diagnostics:snapshot(#{subscriptions => #{a => #{state => active}}},#{state => synchronized})),
        ?assertEqual(#{<<"meters">> => false,<<"analysis">> => false,<<"microphone">> => false},ba_audio_diagnostics:options()),
        ?assertNot(ba_audio_diagnostics:enabled(analysis)),
        ?assertException(error,_,ba_audio_diagnostics:validate_options(#{<<"meters">> => <<"yes">>})),
        ?assertException(error,_,ba_audio_diagnostics:validate_options(#{<<"pcm">> => true})).

%% The native engine's counters arrive in each transport's stats: integer
%% counters are summed, anything else is left out.
native_counters_are_summed_and_allowlisted_test() ->
    ba_test_consent:with(#{inspect => true},fun() ->
    Stats=fun(Packets) -> #{transport => #{role => receiver,open => true,
        stats => #{packets => Packets,late => 1,private => <<"SECRET">>}}} end,
    D=ba_audio_diagnostics:snapshot(#{subscriptions => #{a => Stats(400),b => Stats(100)}},#{}),
    ?assertEqual(ok,ba_audio_diagnostics:validate(D)),
    ?assertEqual(500,maps:get(<<"transport.packets">>,D)),
    ?assertEqual(2,maps:get(<<"transport.late">>,D)),
    ?assertNot(maps:is_key(<<"transport.private">>,D)),
    ?assertEqual(nomatch,binary:match(iolist_to_binary(json:encode(D)),<<"SECRET">>))
    end).

recent_failures_are_bounded_and_payload_free_test() ->
    ba_test_consent:with(#{inspect => true},fun() ->
    S=lists:foldl(fun(_,Acc) -> swarm_diagnostics:count(missed_packet_target,Acc) end,#{},lists:seq(1,100)),
    %% The shared local snapshots also serialize this view, not just the signed projection.
    ?assert(is_list(json:encode(swarm_diagnostics:view(S)))),
    Trace=ba_audio_diagnostics:trace(#{diagnostics => swarm_diagnostics:view(S)}),
    ?assertEqual(16,map_size(Trace)),?assertEqual(ok,ba_audio_diagnostics:validate_trace(Trace)),
    ?assertMatch(#{<<"1">> := #{<<"stage">> := <<"receiver">>,<<"reason">> := <<"missed_packet_target">>}},Trace),
    ?assertException(error,_,ba_audio_diagnostics:validate_trace(Trace#{<<"17">> => maps:get(<<"1">>,Trace)})),
    ?assertException(error,_,ba_audio_diagnostics:validate_trace(#{<<"1">> => #{<<"stage">> => <<"receiver">>,<<"reason">> => <<"bad">>,<<"age_ms">> => 0,<<"pcm">> => <<0>>}}))
    end).
