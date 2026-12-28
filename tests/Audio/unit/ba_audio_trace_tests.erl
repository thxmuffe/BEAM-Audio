-module(ba_audio_trace_tests).
-include_lib("eunit/include/eunit.hrl").

bounded_wire_and_chat_schema_test() ->
    W=swarm_trace:wire(#{reason => <<"missing_frames">>,stage => <<"speaker">>,count => 480,
        rate => 48000,ssrc => 42,position => 1000,session_us => 1234567,secret => <<"never publish">>}),
    ?assertNot(maps:is_key(<<"secret">>,W)),
    ?assertEqual(ok,swarm_trace:validate(W)),
    Text=swarm_trace:text(W),
    ?assertMatch({_,_},binary:match(Text,<<"10.0 ms of audio">>)),
    #{check := Check}=swarm_gossip_record:topic(<<"chat:",(binary:copy(<<"1">>,32))/binary>>),
    ?assertEqual(ok,Check(#{<<"text">> => Text,<<"level">> => <<"trace">>,<<"trace">> => W})),
    ?assertException(error,_,swarm_trace:validate(W#{<<"payload">> => <<"no audio">>})).

%% Reports are only gossiped while the Device's `debug` setting is on.
with_debug(On,Fun) ->
    swarm_settings=ets:new(swarm_settings,[named_table,public]),
    true=ets:insert(swarm_settings,{debug,On}),
    try Fun() after ets:delete(swarm_settings) end.

debug_setting_gates_reports_test() ->
    true=register(swarm_chat,self()),
    try
        with_debug(false,fun() ->
            ok=swarm_chat:trace(#{reason => <<"packet_gap">>}),
            receive {'$gen_cast',{trace,_}} -> ?assert(false) after 50 -> ok end
        end),
        with_debug(true,fun() ->
            ok=swarm_chat:trace(#{reason => <<"packet_gap">>}),
            receive {'$gen_cast',{trace,#{reason := <<"packet_gap">>}}} -> ok after 100 -> ?assert(false) end
        end)
    after unregister(swarm_chat) end.

native_deltas_do_not_repeat_test() ->
    with_debug(true,fun native_deltas/0).
native_deltas() ->
    ok=swarm_trace:sink(fun swarm_chat:incident/2),
    true=register(swarm_chat,self()),
    try
        Incident=#{count => 48,host_ns => 1,position => 192,value => 0,session_us => 1234},
        A=#{speakers => [#{ssrc => 42,rate => 48000,incidents => #{missing_frames => Incident}}]},
        State=ba_audio_trace:sample(A,#{}),
        receive {'$gen_cast',{trace,#{reason := <<"missing_frames">>,count := 48}}} -> ok after 100 -> ?assert(false) end,
        State=ba_audio_trace:sample(A,State),
        receive {'$gen_cast',{trace,_}} -> ?assert(false) after 0 -> ok end,
        B=#{speakers => [#{ssrc => 42,rate => 48000,incidents => #{missing_frames => Incident#{count := 80}}}]},
        _=ba_audio_trace:sample(B,State),
        receive {'$gen_cast',{trace,#{count := 32}}} -> ok after 100 -> ?assert(false) end
    after unregister(swarm_chat) end.

trace_bursts_coalesce_without_losing_counts_test() ->
    Base=#{messages => [],debug => [],present => [],privileges => undefined},
    F=#{reason => <<"late_packet">>,stage => <<"speaker">>,ssrc => 42,count => 2},
    {noreply,A}=swarm_chat:handle_cast({trace,F},Base),
    {noreply,B}=swarm_chat:handle_cast({trace,F#{count := 3}},A),
    [W]=maps:values(maps:get(trace_pending,B)),
    ?assertEqual(5,maps:get(<<"count">>,W)),
    ?assertEqual(1,map_size(maps:get(trace_pending,B))),
    Timer=maps:get(trace_timer,B),
    ?assertEqual(Timer,maps:get(trace_timer,A)),
    ?assert(erlang:read_timer(Timer)>14000),
    erlang:cancel_timer(Timer).

device_status_summarizes_the_interval_without_packet_chat_lines_test() ->
    Events=[swarm_trace:wire(#{reason => R,count => N}) || {R,N} <-
        [{<<"packet_gap">>,7},{<<"recovery_received">>,7},{<<"recovery_requested">>,9},{<<"clock_step">>,1}]],
    Audio=#{broadcast => #{state => running},speaker => #{state => running}},
    W=ba_audio_trace:summary(15000,Events,Audio,0),
    ?assertEqual(ok,swarm_trace:validate(W)),
    ?assertEqual(<<"audio_status">>,maps:get(<<"reason">>,W)),
    Text=swarm_trace:text(W),
    [?assertNotEqual(nomatch,binary:match(Text,S)) || S <-
        [<<"Last 15 s">>,<<"Gaps 7">>,<<"requests 9">>,<<"recovered 7">>,<<"missing 0 frames">>,<<"clock step=1">>]],
    ?assertEqual(nomatch,binary:match(Text,<<"position -1">>)),
    Silent=Audio#{measure => #{audio_app => #{buffers => 120},audio_mic => #{buffers => 0},video => #{buffers => 300},
                               samples => 57600,non_zero_samples => 0,dropped_buffers => 0}},
    FeedText=swarm_trace:text(ba_audio_trace:summary(15000,[],Silent,0)),
    ?assertNotEqual(nomatch,binary:match(FeedText,<<"Feed: app 120 buf, 0/57600 non-zero, drops 0; mic 0, video 300.">>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<"Feed: n/a.">>)),
    Empty=maps:get(measure,Silent),
    Zero=swarm_trace:text(ba_audio_trace:summary(15000,[],Audio#{measure => Empty#{video := #{buffers => 0},audio_app := #{buffers => 0}}},0)),
    ?assertNotEqual(nomatch,binary:match(Zero,<<"Feed: app 0 buf">>)),
    Idle=swarm_trace:text(ba_audio_trace:summary(45000,[],#{},4)),
    ?assertNotEqual(nomatch,binary:match(Idle,<<"Last 45 s">>)),
    ?assertNotEqual(nomatch,binary:match(Idle,<<"unavailable">>)),
    ?assertNotEqual(nomatch,binary:match(Idle,<<"Unqueued: 4">>)).

debug_off_drops_pending_reports_and_gossips_nothing_test() ->
    S=#{messages => [],debug => [],present => [],privileges => undefined,
        trace_pending => #{k => swarm_trace:wire(#{reason => <<"packet_gap">>,count => 3})},trace_overflow => 3,trace_at_ms => 0},
    %% No running settings owner: `debug` is at its default, off.
    {noreply,Next}=swarm_chat:handle_info(flush_trace,S),
    ?assertEqual(#{},maps:get(trace_pending,Next)),
    ?assertEqual(0,maps:get(trace_overflow,Next)),
    ?assertEqual([],maps:get(debug,Next)),
    ?assertEqual(ok,swarm_chat:trace(#{reason => <<"packet_gap">>})),
    erlang:cancel_timer(maps:get(trace_timer,Next)).

command_error_keeps_engine_owner_alive_test() ->
    Port=make_ref(),Tag=make_ref(),
    S=#{port => Port,calls => #{1 => {caller,{self(),Tag}}}},
    Event=#{id => 1,event => <<"error">>,op => <<"start_speaker">>,error => <<"test refusal">>},
    {noreply,#{calls := Empty}}=ba_audio_engine:handle_info({Port,{data,term_to_binary(Event)}},S),
    ?assertEqual(#{},Empty),
    receive {Tag,{error,<<"test refusal">>}} -> ok after 100 -> ?assert(false) end.

distinct_stall_causes_are_preserved_test() ->
    S=#{messages => [],debug => []},
    {noreply,A}=swarm_chat:handle_cast({trace,#{reason => <<"runtime_notice">>,description => <<"packet thread waited">>}},S),
    {noreply,B}=swarm_chat:handle_cast({trace,#{reason => <<"runtime_notice">>,description => <<"Erlang scheduler waited">>}},A),
    ?assertEqual(2,map_size(maps:get(trace_pending,B))).

%% Chat asks swarm_trace for the summary; the writer is registered at start.
summary_writer_is_registered_test() ->
    persistent_term:erase({swarm_trace,reporter}),
    ?assertEqual({none,prev},swarm_trace:report(1000,[],0,prev)),
    ok=swarm_trace:reporter(fun(W,E,O,P) -> {{W,length(E),O},P} end),
    try ?assertEqual({{1000,0,2},prev},swarm_trace:report(1000,[],2,prev))
    after persistent_term:erase({swarm_trace,reporter}) end.

healthy_intervals_never_publish_test() ->
    ok=swarm_trace:reporter(fun ba_audio_trace:report/4),
    try healthy_intervals()
    after persistent_term:erase({swarm_trace,reporter}) end.
healthy_intervals() ->
    with_debug(true,fun() ->
        Base=#{messages => [],debug => []},
        {noreply,A}=swarm_chat:handle_info(flush_trace,Base),
        erlang:cancel_timer(maps:get(trace_timer,A)),
        B=lists:foldl(fun(R,S) ->
            {noreply,Next}=swarm_chat:handle_cast({trace,#{reason => R}},S),Next
        end,A,[<<"clock_slew">>,<<"capture_started">>,<<"engine_report_resumed">>,<<"recovery_received">>]),
        {noreply,C}=swarm_chat:handle_info(flush_trace,B),
        erlang:cancel_timer(maps:get(trace_timer,C)),
        ?assertEqual([],maps:get(debug,C))
    end).

problem_reports_test() ->
    Audio=#{broadcast => #{state => running},speaker => #{state => ready}},
    {none,A}=ba_audio_trace:report(15000,[],Audio,0,{[],0}),
    Running=Audio#{speaker := #{state => running},measure => #{samples => 480}},
    {none,B}=ba_audio_trace:report(15000,[],Running,0,A),
    Events=[swarm_trace:wire(#{reason => R}) || R <-
        [<<"clock_slew">>,<<"hardware_activation_failed">>,<<"engine_report_stalled">>,<<"audio_engine_down">>]],
    {W,_}=ba_audio_trace:report(15000,Events,Running,0,B),
    Text=swarm_trace:text(W),
    [?assertNotEqual(nomatch,binary:match(Text,T)) || T <-
        [<<"hardware activation failed">>,<<"engine report stalled">>,<<"audio engine down">>]],
    ?assertEqual(nomatch,binary:match(Text,<<"clock slew">>)),
    Failed=Running#{speaker := #{state => error}},
    {#{},C}=ba_audio_trace:report(15000,[],Failed,0,B),
    {none,C}=ba_audio_trace:report(15000,[],Failed,0,C),
    {none,B}=ba_audio_trace:report(15000,[],Running,0,C),
    Dropped=Running#{measure := #{dropped_buffers => 2}},
    {#{},D}=ba_audio_trace:report(15000,[],Dropped,0,B),
    {none,D}=ba_audio_trace:report(15000,[],Dropped,0,D),
    {#{},D}=ba_audio_trace:report(15000,[],Dropped,1,D).
