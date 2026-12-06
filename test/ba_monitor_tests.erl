-module(ba_monitor_tests).
-include_lib("eunit/include/eunit.hrl").

level_interest_from_peer_cancels_pending_request_test() ->
    true=register(ba_gossip,self()),
    try
        {noreply,Requested}=ba_audio_observer:handle_cast(request_levels,#{}),
        Timer=maps:get(interest_timer,Requested),
        {noreply,Coalesced}=ba_audio_observer:handle_cast(levels_interest,Requested),
        ?assertNot(maps:is_key(interest_timer,Coalesced)),
        ?assertMatch(#{levels_pending := true},Coalesced),
        {noreply,Coalesced}=ba_audio_observer:handle_info({timeout,Timer,announce_interest},Coalesced),
        receive {'$gen_cast',{make,session,<<"levels_interest">>,_}} -> error(redundant_interest)
        after 0 -> ok end,
        {noreply,Coalesced}=ba_audio_observer:handle_cast(request_levels,Coalesced)
    after unregister(ba_gossip) end.

rate_includes_bursts_between_refreshes_and_uses_actual_elapsed_time_test() ->
    F=fun(Total) -> #{<<"device">> => <<"D">>,<<"session">> => #{<<"session">> => <<"S">>},
        <<"gossip_stats">> => #{<<"received">> => Total,<<"last_second">> => 1,<<"rejected">> => 0}} end,
    {_,Previous}=ba_cli_monitor:refresh_rates([F(100)],#{},1000),
    {[Frame],_}=ba_cli_monitor:refresh_rates([F(250)],Previous,2500),
    ?assertMatch(#{<<"gossip_stats">> := #{<<"per_second">> := 100,<<"since_refresh">> := 150,
        <<"refresh_ms">> := 1500}},Frame),
    {[Reset],_}=ba_cli_monitor:refresh_rates([F(2)],Previous,3000),
    ?assertNot(maps:is_key(<<"per_second">>,maps:get(<<"gossip_stats">>,Reset))).

render_session_graph_totals_and_four_gossip_lines_test() ->
    View=#{<<"session">> => #{<<"name">> => <<"Test">>},<<"state">> => <<"authorized">>,<<"devices">> => [],
        <<"recent_gossip">> => [<<"older">>,<<"one">>,<<"two">>,<<"three">>,<<"four">>],
        <<"gossip_stats">> => #{<<"received">> => 12,<<"last_second">> => 5,<<"rejected">> => 2},
        <<"graph_scope">> => <<"session">>,<<"graph_coverage">> => #{<<"reported">> => 4,<<"missing">> => []},
        <<"graph_stats">> => #{<<"neighbour_connections">> => 3,<<"stream_connections">> => 3,<<"open_streams">> => 2,
            <<"held_streams">> => 1,<<"neighbour_path_nodes">> => #{<<"min">> => 2,<<"max">> => 4}}},
    Text=iolist_to_binary(ba_cli_monitor:render(View)),
    ?assertMatch({match,_},re:run(Text,<<"Session graph  Links 3 \\| Streams 3 \\| Open 2 \\| Held 1">>)),
    ?assertMatch({match,_},re:run(Text,<<"Path nodes   Neighbours 2-4">>)),
    ?assertNotEqual(nomatch,binary:match(Text,
        <<"\n\nGossip  12 total | 5 in last 1 s | 2 rejected\none\ntwo\nthree\nfour\n">>)),
    ?assertEqual(nomatch,binary:match(Text,<<"older">>)).

render_distinguishes_unavailable_gossip_from_empty_feed_test() ->
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => []},
    Old=iolist_to_binary(ba_cli_monitor:render(View#{<<"recent_gossip">> => null})),
    Quiet=iolist_to_binary(ba_cli_monitor:render(View#{<<"recent_gossip">> => []})),
    ?assertNotEqual(nomatch,binary:match(Old,<<"Gossip unavailable. Restart this Device">>)),
    ?assertMatch({match,_},re:run(Quiet,<<"-+\n\n\n\n\n\n$">>)).

device_session_activity_test() ->
    Running=#{audio => #{broadcast => #{state => running}}},
    Offer=#{source_key => <<"default-output">>,paused => false},
    ?assertEqual(empty,ba_device_state:session_activity([],#{},#{})),
    ?assertEqual(quiet,ba_device_state:session_activity([<<"peer">>],#{},#{offers => [Offer#{paused := true}]})),
    ?assertEqual(on_air,ba_device_state:session_activity([],Running,#{})),
    ?assertEqual(on_air,ba_device_state:session_activity([],#{},#{offers => [Offer]})).

render_keeps_clock_details_out_of_the_console_test() ->
    Session=#{<<"name">> => <<"Together">>,<<"activity">> => <<"quiet">>},
    View=#{<<"session">> => Session,<<"state">> => <<"authorized">>,<<"devices">> => []},
    Clock=#{<<"state">> => <<"synchronized">>,<<"utc_time_ns">> => 1794941608123456789,<<"age_ns">> => 12000000000,
        <<"source">> => <<"ntp">>,<<"reference">> => <<"ntp.metas.ch">>,<<"last_error">> => null},
    Text=iolist_to_binary(ba_cli_monitor:render(View#{<<"clock">> => Clock})),
    ?assertMatch({match,_},re:run(Text,<<"^BEAM-Audio Monitor running\n\nTogether\nResponse time: N/A\nQuiet\n\n"
        "Device +Status +ID +Mic +Speaker +On air +Delay\n-+\n$">>)),
    Green=unicode:characters_to_binary(ba_cli_monitor:render(View,true)),
    ?assertNotEqual(nomatch,binary:match(Green,<<27,"[32mQuiet",27,"[0m">>)),
    Red=unicode:characters_to_binary(ba_cli_monitor:render(View#{<<"session">> := Session#{<<"activity">> := <<"on_air">>}},true)),
    ?assertNotEqual(nomatch,binary:match(Red,<<27,"[31mOn air",27,"[0m">>)),
    Empty=unicode:characters_to_binary(ba_cli_monitor:render(View#{<<"session">> := Session#{<<"activity">> := <<"empty">>}},true)),
    ?assertNotEqual(nomatch,binary:match(Empty,<<27,"[90mEmpty",27,"[0m">>)).

render_shared_response_time_and_readiness_test() ->
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => []},
    Render=fun(P) -> iolist_to_binary(ba_cli_monitor:render(View#{<<"clock">> => #{<<"offset_policy">> => P}})) end,
    ?assertNotEqual(nomatch,binary:match(Render(#{<<"offset_ms">> => 150,<<"ready">> => true,
        <<"measured_ms">> => 92,<<"measurement_count">> => 2}),<<"Response time: 150 ms\n">>)),
    ?assertNotEqual(nomatch,binary:match(Render(#{<<"offset_ms">> => 800,<<"ready">> => false}),<<"Response time: 800 ms (not ready)">>)),
    ?assertNotEqual(nomatch,binary:match(Render(#{}),<<"Response time: N/A">>)).

render_missing_levels_is_not_silence_test() ->
    Id=binary:copy(<<"A">>,64),Entry=#{<<"state">> => <<"running">>,<<"consent">> => true,<<"available">> => true},
    View=#{<<"session">> => #{<<"name">> => <<"Test">>,<<"session">> => binary:copy(<<"B">>,32)},<<"state">> => <<"authorized">>,
        <<"devices">> => [#{<<"id">> => Id,<<"state">> => <<"ok">>,<<"capabilities">> => #{<<"audio">> => #{<<"broadcast">> => Entry}}}]},
    Text=iolist_to_binary(ba_cli_monitor:render(View)),
    %% Missing levels are left out, never shown as silence.
    ?assertEqual(nomatch,binary:match(Text,<<"-96.0">>)),
    ?assertMatch({match,_},re:run(Text,<<"- +- +ON AIR +-\n">>)).


render_ready_speaker_and_active_microphone_in_red_test() ->
    Audio=#{<<"speaker">> => #{<<"state">> => <<"ready">>},
            <<"microphone">> => #{<<"state">> => <<"running">>}},
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => [
        #{<<"name">> => <<"Phone">>,<<"id">> => <<"AAAAAAAA">>,<<"state">> => <<"ok">>,
          <<"privileges">> => [<<"grant">>,<<"on_air">>,<<"ban">>],
          <<"capabilities">> => #{<<"audio">> => Audio}}]},
    Text=unicode:characters_to_binary(ba_cli_monitor:render(View,true)),
    [?assertNotEqual(nomatch,binary:match(Text,Mark)) ||
        Mark <- [<<27,"[31mlive">>,<<27,"[31mready">>,
                 <<27,"[33m+">>,<<27,"[36m", "♪"/utf8>>,<<27,"[35m", "⊘"/utf8>>]].

render_fresh_peak_and_delay_in_device_row_test() ->
    Audio=#{<<"microphone">> => #{<<"state">> => <<"running">>,<<"peak_db">> => -25.4,<<"meter_age_ms">> => 20},
            <<"speaker">> => #{<<"state">> => <<"running">>,<<"peak_db">> => -18,<<"meter_age_ms">> => 6000}},
    Row=#{<<"id">> => <<"AAAAAAAA">>,<<"name">> => <<"Phone">>,<<"state">> => <<"ok">>,
          <<"reported_delay_ms">> => 83,<<"reported_delay_age_ms">> => 50,
          <<"capabilities">> => #{<<"audio">> => Audio}},
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => [Row]},
    Text=unicode:characters_to_binary(ba_cli_monitor:render(View)),
    ?assertMatch({match,_},re:run(Text,<<"Phone +Connected +AAAAAAAA +-25dB +~?-18dB +Air - +83 ms">>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<"~-18dB">>)),
    Older=unicode:characters_to_binary(ba_cli_monitor:render(View#{<<"devices">> := [Row#{<<"reported_delay_age_ms">> := 8000}]})),
    ?assertNotEqual(nomatch,binary:match(Older,<<"~83 ms">>)).

gossiped_levels_keep_the_last_observation_for_each_signal_test() ->
    Speaker=#{<<"peak_db">> => -9.0,<<"rms_db">> => -14.0,<<"meter_age_ms">> => 10},
    Mic=Speaker#{<<"peak_db">> := -3.0},
    Report=fun(Time,Levels,S) -> ba_audio_observer:handle_cast({reported_levels,<<"peer">>,
        #{<<"sampled_at_ms">> => Time,<<"levels">> => Levels}},S) end,
    {noreply,S1}=Report(20,#{<<"speaker">> => Speaker},#{}),
    {noreply,S2}=Report(21,#{<<"microphone">> => Mic},S1),
    ?assertEqual({noreply,S2},Report(19,#{<<"speaker">> => Mic},S2)),
    {reply,Levels,_}=ba_audio_observer:handle_call(session_levels,undefined,S2),
    ?assertMatch(#{<<"peer">> := #{<<"speaker">> := #{<<"peak_db">> := -9.0},
        <<"microphone">> := #{<<"peak_db">> := -3.0}}},Levels).

native_levels_have_one_row_per_signal_test() ->
    Level=fun(Peak,Age) -> #{peak_db => Peak,rms_db => Peak-3,meter_age_ms => Age} end,
    S=#{instance => binary:copy(<<"A">>,32),revision => 0,audio_view => #{levels =>
        #{microphone => Level(-6.0,0),speaker => Level(-12.0,0),broadcast => Level(-18.0,0)}}},
    ba_test_consent:with(#{inspect => true},fun() ->
        {reply,Local,_}=ba_session_device_handler:handle_call(status,undefined,S),
        ?assertMatch(#{microphone := #{meter := #{<<"peak_db">> := -6.0}},
            speaker := #{meter := #{<<"peak_db">> := -12.0,<<"meter_stage">> := <<"output_submitted">>}},
            broadcast := #{meter := #{<<"peak_db">> := -18.0}}},maps:get(audio,Local)),
        {reply,Metrics,_}=ba_session_device_handler:handle_call(capability_metrics,undefined,S),
        ?assertNot(maps:is_key(<<"audio_meters">>,Metrics)),
        ?assertMatch(#{<<"microphone">> := #{<<"peak_db">> := -6.0},<<"speaker">> := #{<<"peak_db">> := -12.0},
            <<"broadcast">> := #{<<"peak_db">> := -18.0}},maps:get(<<"audio">>,Metrics)),
        ?assertNot(maps:is_key(<<"peak_db">>,maps:get(<<"speaker">>,
            maps:get(<<"audio">>,maps:get(monitor,Local))))),
        {reply,Expired,_}=ba_session_device_handler:handle_call(status,undefined,S#{audio_observed_at => erlang:monotonic_time(millisecond)-1001}),
        ?assertNot(maps:is_key(meter,maps:get(speaker,maps:get(audio,Expired),#{})))
    end).

normal_capabilities_include_label_but_not_metrics_test() ->
    OldName=os:getenv("BA_DEVICE_NAME"),os:putenv("BA_DEVICE_NAME","Test Device"),
    Old=application:get_env(ba_device,audio_automation),application:set_env(ba_device,audio_automation,true),
    try
        S=#{active => #{},enabled => false,instance => binary:copy(<<"A">>,32),revision => 0,
            audio_diagnostics => #{<<"transport.packets">> => 3},
            audio => #{broadcast => #{state => running,blocks => 5,frames => 100,
                meter => #{<<"peak_db">> => -3.0,<<"rms_db">> => -6.0,<<"meter_age_ms">> => 1,<<"meter_stage">> => <<"capture">>}}}},
        {reply,Normal,_}=ba_session_device_handler:handle_call(capabilities,undefined,S),
        %% The label carries the Device type first (Mac, iPhone, ...), see ba_device_label:display/1.
        ?assertEqual(<<(ba_device_label:display(<<"Test Device">>))/binary," | AAAAAAAA">>,maps:get(<<"device_name">>,Normal)),
        ?assertNot(maps:is_key(<<"audio_diagnostics">>,Normal)),
        Entry=maps:get(<<"broadcast">>,maps:get(<<"audio">>,Normal)),
        ?assertEqual([<<"available">>,<<"consent">>,<<"state">>],lists:sort(maps:keys(Entry))),
        {reply,Metrics,_}=ba_test_consent:with(#{inspect => true},
            fun() -> ba_session_device_handler:handle_call(capability_metrics,undefined,S) end),
        ?assertEqual(maps:get(<<"device_name">>,Normal),maps:get(<<"device_name">>,Metrics)),
        ?assertMatch(#{<<"transport.packets">> := 3,<<"diagnostics.analysis">> := true},maps:get(<<"audio_diagnostics">>,Metrics)),
        M=maps:get(<<"broadcast">>,maps:get(<<"audio">>,Metrics)),
        ?assertEqual(-3.0,maps:get(<<"peak_db">>,M)),?assertEqual(100,maps:get(<<"frames">>,M))
    after
        case OldName of false -> os:unsetenv("BA_DEVICE_NAME");_ -> os:putenv("BA_DEVICE_NAME",OldName) end,
        case Old of undefined -> application:unset_env(ba_device,audio_automation);{ok,X} -> application:set_env(ba_device,audio_automation,X) end end.

render_devices_in_app_order_and_opt_in_color_test() ->
    Id=binary:copy(<<"A">>,64),Other=binary:copy(<<"B">>,64),
    Running=#{<<"state">> => <<"running">>},
    Name = <<"Paavo’s iPhone (2)"/utf8>>,
    View=#{<<"session">> => #{<<"name">> => <<"Together">>,<<"activity">> => <<"on_air">>},<<"state">> => <<"authorized">>,
        <<"devices">> => [#{<<"id">> => Id,<<"name">> => Name,<<"state">> => <<"ok">>,
            <<"capabilities">> => #{<<"audio">> => #{<<"speaker">> => Running,<<"microphone">> => Running,<<"broadcast">> => Running}}},
            #{<<"id">> => Other,<<"state">> => <<"connecting">>}]},
    Plain=unicode:characters_to_binary(ba_cli_monitor:render(View)),
    ?assertEqual(1,length(binary:matches(Plain,Name))),
    ?assertEqual(1,length(binary:matches(Plain,binary:part(Id,0,12)))),
    ?assertEqual(1,length(binary:matches(Plain,binary:part(Other,0,12)))),
    [_,Table]=binary:split(Plain,<<"On air\n\n">>),
    [Header,_Rule,First,Second,<<>>]=binary:split(Table,<<"\n">>,[global]),
    ?assertEqual({0,byte_size(Name)},binary:match(First,Name)),
    ?assertMatch({match,_},re:run(First,<<"Connected +AAAAAAAAAAAA +live +playing +ON AIR +-$">>)),
    ?assertMatch({match,_},re:run(Second,<<"^Device +connecting +BBBBBBBBBBBB +- +- +Air - +-$">>)),
    [begin
         [BeforeFirst,_]=binary:split(First,Value),
         [BeforeHeader,_]=binary:split(Header,Label),
         ?assertEqual(string:length(BeforeHeader),string:length(BeforeFirst))
     end || {Label,Value} <- [{<<"Mic">>,<<"live">>},{<<"Speaker">>,<<"playing">>}]],
    ?assertEqual(nomatch,binary:match(Plain,<<27>>)),
    Color=unicode:characters_to_binary(ba_cli_monitor:render(View,true)),
    [?assertNotEqual(nomatch,binary:match(Color,<<27,"[31m",Live/binary>>))
     || Live <- [<<"live">>,<<"playing">>,<<"ON AIR">>]],
    ?assertEqual(nomatch,binary:match(Color,<<27,"[32m">>)),
    ?assertNotEqual(nomatch,binary:match(Color,<<27,"[90m">>)).

render_untrusted_device_names_without_terminal_controls_test() ->
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => [
        #{<<"id">> => binary:copy(<<"A">>,64),<<"name">> => <<"Phone",27,"[2J",10,"spoof">>,<<"state">> => <<"connecting">>}]},
    Text=unicode:characters_to_binary(ba_cli_monitor:render(View)),
    ?assertEqual(nomatch,binary:match(Text,<<27>>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<"Phone?[2J?spoof">>)).

render_channel_error_and_failure_history_test() ->
    View=#{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => [
        #{<<"id">> => binary:copy(<<"A">>,64),<<"state">> => <<"ok">>,<<"capabilities">> => #{
            <<"audio">> => #{<<"speaker">> => #{<<"state">> => <<"error">>,<<"error">> => <<"output_closed">>}},
            <<"audio_diagnostics">> => #{<<"clock.state">> => <<"synchronized">>,
                <<"transport.failure.invalid_timing">> => 2}}}]},
    Text=unicode:characters_to_binary(ba_cli_monitor:render(View,true)),
    ?assertNotEqual(nomatch,binary:match(Text,<<27,"[33m  ! Speaker: output_closed">>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<27,"[90m  Failure history: transport.failure.invalid_timing: 2">>)).

render_healthy_rows_stay_one_line_with_engine_diagnostics_test() ->
    View=fun(D) -> #{<<"session">> => #{},<<"state">> => <<"authorized">>,<<"devices">> => [
        #{<<"id">> => binary:copy(<<"A">>,64),<<"state">> => <<"ok">>,<<"capabilities">> => #{<<"audio_diagnostics">> => D}}]} end,
    Plain=iolist_to_binary(ba_cli_monitor:render(View(#{}))),
    ?assertEqual(Plain,iolist_to_binary(ba_cli_monitor:render(View(#{<<"transport.packets">> => 960,
        <<"transport.late">> => 2,<<"transport.recovered">> => 5,<<"transport.sent">> => 704})))),
    ?assertEqual(Plain,iolist_to_binary(ba_cli_monitor:render(View(#{<<"diagnostics.analysis">> => false,
        <<"diagnostics.meters">> => false})))).

%% A Device that has not answered for five minutes is no longer listed; one that answers again is.
stale_devices_are_hidden_test() ->
    Row=fun(Id,State) -> #{<<"id">> => Id,<<"state">> => State} end,
    Frame=fun(Rows) -> [#{<<"devices">> => Rows}] end,
    Ids=fun(Frames) -> [maps:get(<<"id">>,R) || #{<<"devices">> := Rs} <- Frames,R <- Rs] end,
    {F1,S1}=ba_cli_monitor:hide_stale(Frame([Row(<<"me">>,<<"ok">>),Row(<<"old">>,<<"timeout">>)]),#{},0),
    ?assertEqual([<<"me">>,<<"old">>],Ids(F1)),
    {F2,S2}=ba_cli_monitor:hide_stale(Frame([Row(<<"me">>,<<"ok">>),Row(<<"old">>,<<"timeout">>)]),S1,299000),
    ?assertEqual([<<"me">>,<<"old">>],Ids(F2)),
    {F3,S3}=ba_cli_monitor:hide_stale(Frame([Row(<<"me">>,<<"ok">>),Row(<<"old">>,<<"timeout">>)]),S2,301000),
    ?assertEqual([<<"me">>],Ids(F3)),
    {F4,_}=ba_cli_monitor:hide_stale(Frame([Row(<<"me">>,<<"ok">>),Row(<<"old">>,<<"ok">>)]),S3,302000),
    ?assertEqual([<<"me">>,<<"old">>],Ids(F4)).

render_local_device_after_rule_and_cap_16_others_test() ->
    Peers=[#{<<"id">> => list_to_binary(lists:flatten(io_lib:format("~64.16.0b",[N]))),
             <<"name">> => iolist_to_binary(["Peer-",integer_to_list(N)]),<<"state">> => <<"ok">>}
           || N <- lists:seq(1,20)],
    Local=#{<<"id">> => binary:copy(<<"0">>,64),<<"name">> => <<"Local">>,<<"state">> => <<"ok">>,<<"local">> => true},
    Text=iolist_to_binary(ba_cli_monitor:render(#{<<"session">> => #{<<"name">> => <<"Test">>},
        <<"state">> => <<"authorized">>,<<"devices">> => Peers++[Local]})),
    Lines=binary:split(Text,<<"\n">>,[global]),
    RuleIdx=length(lists:takewhile(fun(L) -> binary:match(L,<<"----">>) =:= nomatch end,Lines))+1,
    ?assertEqual(nomatch,binary:match(iolist_to_binary(lists:sublist(Lines,RuleIdx)),<<"Local">>)),
    ?assertNotEqual(nomatch,binary:match(lists:nth(RuleIdx+1,Lines),<<"Local">>)),
    ?assertEqual(<<>>,lists:nth(RuleIdx+2,Lines)),
    ?assertNotEqual(nomatch,binary:match(lists:nth(RuleIdx+3,Lines),<<"Peer-1">>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<"Peer-16">>)),
    ?assertEqual(nomatch,binary:match(Text,<<"Peer-17">>)).
