-module(ba_response_time_tests).
-include_lib("eunit/include/eunit.hrl").

response_time_limit_test() ->
    ?assertEqual(ok,ba_response_setting:valid(10000)),
    ?assertEqual({error,invalid_response_time},ba_response_setting:valid(10001)),
    [?assertEqual(ok,ba_response_setting:valid_selection(Mode)) || Mode <- [<<"fast">>,<<"automatic">>,<<"safe">>,<<"automatic-4">>,<<"automatic+4">>,0,150,3000,10000]],
    [?assertEqual({error,invalid_response_time},ba_response_setting:valid_selection(Wrong)) || Wrong <- [<<"slow">>,<<"automatic+5">>,<<"automatic2">>]],
    ?assertEqual({error,invalid_response_time},ba_response_setting:valid_margin(75)).

%% Fast halves Automatic's margin and may fall to 50 ms, Safe doubles it and stays at 200 ms or more;
%% no mode exceeds the limit.
fast_and_safe_scale_automatics_margin_and_floor_test() ->
    Fast=ba_response_time:target(ns(300),50),
    Normal=ba_response_time:target(ns(300),100),
    Safe=ba_response_time:target(ns(300),200),
    ?assert(Fast<Normal),
    ?assert(Normal<Safe),
    ?assertEqual(Normal-300,round((Safe-300)/2)),
    ?assertEqual(50,ba_response_time:target(ns(1),50)),
    ?assertEqual(100,ba_response_time:target(ns(1),100)),
    ?assertEqual(200,ba_response_time:target(ns(1),200)),
    [?assertEqual(10000,ba_response_time:target(ns(60000),Percent)) || Percent <- [50,100,200]].

%% Every step towards safe gives a longer Response time, on a quick network too.
each_step_is_slower_test() ->
    Margins=[ba_response_setting:margin_percent({automatic,N}) || N <- lists:seq(-4,4)],
    ?assertEqual([6,13,25,50,100,200,400,800,1600],Margins),
    [?assertEqual(lists:usort(Times),Times) || Ms <- [5,60,300],Times <- [[ba_response_time:target(ns(Ms),P) || P <- Margins]]].

%% Choosing Fast or Safe keeps the Response time in force and writes its margin; Automatic writes none.
fast_and_safe_selections_write_the_margin_test() ->
    graph(),
    true=register(ba_gossip,self()),
    try
        [begin
            S=#{state => authorized,id => <<"writer">>,session => binary:copy(<<"A">>,32),held => [<<"grant">>],
                settings => #{<<"response_setting">> => {1,#{<<"response_ms">> => 350,<<"automatic">> => false}}}},
            {ok,Next}=ba_response_setting:select(#{<<"selection">> => Mode},S),
            {350,true,Revision,true}=ba_response_setting:setting(Next),
            ?assertMatch({_,_,Percent},ba_response_setting:control(Next)),
            receive {'$gen_cast',{make,session,<<"response_setting">>,#{<<"response_ms">> := 350,<<"automatic">> := true}=Body,Revision}} ->
                ?assertEqual(Percent=/=100,is_map_key(<<"margin">>,Body)),
                ?assertEqual(Percent,maps:get(<<"margin">>,Body,100))
            after 100 -> error({setting_not_written,Mode}) end,
            {ok,Repeated}=ba_response_setting:select(#{<<"selection">> => Mode},Next),
            {350,true,NewRevision,true}=ba_response_setting:setting(Repeated),
            ?assert(NewRevision>Revision),
            receive {'$gen_cast',{make,session,<<"response_setting">>,#{<<"response_ms">> := 350,<<"automatic">> := true},NewRevision}} -> ok
            after 100 -> error({repeated_selection_not_written,Mode}) end
        end || {Mode,Percent} <- [{<<"fast">>,50},{<<"safe">>,200},{<<"automatic">>,100},{<<"automatic-3">>,13},{<<"automatic+2">>,400}]]
    after unregister(ba_gossip),ungraph() end.

%% The on_air right is enough to set the Response time; without a right nothing is written.
on_air_sets_the_response_time_itself_test() ->
    graph(),
    true=register(ba_gossip,self()),
    try
        S=#{state => authorized,id => <<"mac">>,session => binary:copy(<<"A">>,32),held => [<<"on_air">>],settings => #{}},
        {ok,Next}=ba_response_setting:select(#{<<"selection">> => <<"safe">>},S),
        ?assertMatch({{1500,true,_,true},true,200},ba_response_setting:control(Next)),
        receive {'$gen_cast',{make,session,<<"response_setting">>,#{<<"margin">> := 200},_}} -> ok
        after 100 -> error(setting_not_written) end,
        None=S#{held := [<<"ban">>]},
        ?assertEqual({{error,forbidden},None},ba_response_setting:select(#{<<"selection">> => <<"safe">>},None)),
        receive {'$gen_cast',_} -> error(written_without_a_right) after 0 -> ok end
    after unregister(ba_gossip),ungraph() end.

%% Each Device counts once, with its newest batch; batches weigh by their size.
each_device_counts_once_with_its_newest_batch_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report_ms(<<"a">>,1,30,Now,S),
        {noreply,S2}=report_ms(<<"b">>,3,70,Now,S1),
        ?assertMatch(#{measured_ms := 60,slowest_fresh_ms := 70,measurement_count := 4},ba_response_time:view()),
        %% The same report by another route, or an older one, changes nothing.
        ?assertEqual({noreply,S2},report_ms(<<"a">>,1,30,Now,S2)),
        {noreply,_}=report_ms(<<"a">>,1,90,Now+1,S2),
        ?assertMatch(#{measured_ms := 75,measurement_count := 4},ba_response_time:view()),
        ?assertMatch(#{<<"a">> := #{reported_delay_ms := 90},<<"b">> := #{reported_delay_ms := 70}},
                     ba_response_time:delay_reports())
    end).

warmup_uses_the_slowest_listener_after_five_seconds_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,S1}=report_ms(<<"slow">>,1,170,now_ms(),S),
        {{warmup,_,_,_},Timer,Started}=maps:get(analysis,S1),
        {noreply,S2}=report_ms(<<"slow">>,1,228,Started+1,S1),
        {noreply,S3}=report_ms(<<"fast">>,100,10,Started+1,S2),
        ?assertMatch({{warmup,456,_,_},Timer,Started},maps:get(analysis,S3)),
        ?assert(erlang:read_timer(Timer)>4000),
        expect_no_response(),
        finish(Timer,S3),
        expect_response(547)
    end) end).

rising_peak_extends_warmup_and_survives_a_lower_batch_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,A}=report_ms(<<"one">>,1,100,now_ms(),S),
        {{warmup,_,_,Limit},Old,Started}=maps:get(analysis,A),
        erlang:cancel_timer(Old),
        Short=erlang:start_timer(500,self(),response_analysis),
        Late=A#{analysis := {{warmup,400,400,Limit},Short,Started}},
        {noreply,B}=report_ms(<<"one">>,1,350,Started+1,Late),
        {{warmup,653,653,Limit},Extended,Started}=maps:get(analysis,B),
        ?assert(erlang:read_timer(Extended)>2500),
        ?assertEqual(false,erlang:read_timer(Short)),
        {noreply,C}=report_ms(<<"one">>,1,100,Started+2,B),
        expect_no_response(),
        finish(Extended,C),
        expect_response(784)
    end) end).

warmup_extension_is_bounded_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Timer=erlang:start_timer(200,self(),response_analysis),
        Limit=erlang:monotonic_time(millisecond)+1000,
        Started=now_ms()-19000,
        Late=S#{analysis := {{warmup,400,400,Limit},Timer,Started}},
        {noreply,B}=report_ms(<<"one">>,1,350,now_ms(),Late),
        {{warmup,653,653,Limit},Extended,Started}=maps:get(analysis,B),
        Left=erlang:read_timer(Extended),
        ?assert(is_integer(Left) andalso Left=<1000),
        finish(Extended,B),
        expect_response(784)
    end) end).

fast_filters_a_single_slow_batch_before_gossip_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S) ->
        Fast=S#{margin := 50,offset_ms := 60},
        A=local_report_ms(250,10,Fast),
        B=local_report_ms(250,3800,A),
        C=local_report_ms(250,10,B),
        receive {'$gen_cast',{report,_,_}} -> error(spike_published) after 0 -> ok end,
        D=local_report_ms(250,300,C),
        _=local_report_ms(250,300,D),
        receive {'$gen_cast',{report,250,Sum}} -> ?assertEqual(ns(250*300),Sum)
        after 0 -> error(sustained_delay_ignored) end
    end) after unregister(ba_watch) end.

%% A step of the parameter uses the delays already measured, at once and in both directions.
a_step_recalculates_from_the_known_delays_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,Known}=report_ms(<<"one">>,250,243,now_ms(),S#{offset_ms := 700,warming := false}),
        Value=fun(Percent) -> round(1.2*ba_response_time:target(ns(243),Percent)) end,
        Down=step(1,50,Known),
        expect_response(Value(50)),
        {noreply,Set}=ba_response_time:handle_cast({setting,{Value(50),true,2,true},true,50},Down),
        _=step(3,200,Set),
        expect_response(Value(200))
    end) end).

%% After fixed values nobody has reported for a while: the last known delays do until fresh ones come.
old_delays_count_until_fresh_ones_arrive_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,Known}=report_ms(<<"one">>,250,400,now_ms()-60000,S#{offset_ms := 700,automatic := false}),
        Stepped=step(1,50,Known),
        Old=round(1.2*ba_response_time:target(ns(400),50)),
        expect_response(Old),
        {noreply,Set}=ba_response_time:handle_cast({setting,{Old,true,2,true},true,50},Stepped),
        {noreply,_}=report_ms(<<"one">>,250,100,now_ms(),Set),
        expect_response(round(1.2*ba_response_time:target(ns(100),50)))
    end) end).

%% The page gets each new measurement once: a listener's, and the slowest of a summary.
each_new_measurement_is_shown_once_test() ->
    graph(),
    Groups=case pg:start_link(ba_published_state) of {ok,P} -> unlink(P),P;_ -> undefined end,
    _=ba_published_state:subscribe(ba_delay_view),
    try with_state(fun(S) ->
        Now=now_ms(),
        {noreply,One}=report_ms(<<"one">>,10,75,Now,S),
        {noreply,Same}=report_ms(<<"one">>,10,75,Now,One),
        {noreply,_}=ba_response_time:handle_cast({folded,<<"child">>,ba_fold:merge([ba_fold:batch(1,ns(800),Now),ba_fold:batch(1,ns(300),Now)])},Same),
        Shown=fun() -> receive {published_state,_,ba_delay_view,Ms} -> Ms after 0 -> none end end,
        ?assertEqual([75.0,800.0,none],[Shown(),Shown(),Shown()])
    end) after ba_published_state:unsubscribe(ba_delay_view),[gen_server:stop(Groups) || is_pid(Groups)],ungraph() end.

%% With no delay known yet, the first report decides.
the_first_report_decides_when_nothing_is_known_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Stepped=step(1,50,S),
        expect_no_response(),
        {noreply,_}=report_ms(<<"one">>,250,100,now_ms(),Stepped),
        expect_response(round(1.2*ba_response_time:target(ns(100),50)))
    end) end).

%% A listener says its latest delay as soon as the parameter changes, without measuring again.
a_listener_shares_its_latest_delay_on_a_step_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S) ->
        Quiet=local_report_ms(10,100,S#{writer := false,offset_ms := 500}),
        {noreply,_}=ba_response_time:handle_cast({setting,{500,true,1,true},false,50},Quiet#{active := [one]}),
        Sum=ns(1000),
        receive {'$gen_cast',{report,10,Sum}} -> ok after 0 -> error(latest_delay_not_shared) end
    end) after unregister(ba_watch) end.

fast_recovers_from_an_inflated_budget_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Fast=S#{margin := 50,offset_ms := 5063,warming := false},
        {noreply,A}=report_ms(<<"one">>,250,243,now_ms(),Fast),
        {down,Timer,Started}=maps:get(analysis,A),
        ?assert(erlang:read_timer(Timer)=<10000),
        {noreply,B}=report_ms(<<"one">>,250,243,Started+6000,A),
        finish(Timer,B),
        expect_response(round(1.2*ba_response_time:target(ns(243),50)))
    end) end).

emergency_bypasses_warmup_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,A}=report_ms(<<"one">>,1,2000,now_ms(),S),
        ?assertMatch(#{warming := false,analysis := undefined},A),
        expect_response(3263)
    end) end).

excess_requires_two_listeners_and_two_minutes_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,First}=report_ms(<<"one">>,1,100,now_ms(),S#{warming := false}),
        ?assertEqual(undefined,maps:get(analysis,First)),
        {noreply,Down}=report_ms(<<"two">>,1,100,now_ms(),First),
        {down,Timer,Started}=maps:get(analysis,Down),
        ?assert(erlang:read_timer(Timer)>timer:seconds(119)),
        expect_no_response(),
        {noreply,Next}=report_ms(<<"one">>,1,120,Started+1,Down),
        finish(Timer,Next),
        expect_response(261)
    end) end).

overage_interrupts_decrease_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,A}=report_ms(<<"one">>,1,100,now_ms(),S#{warming := false}),
        {noreply,B}=report_ms(<<"two">>,1,100,now_ms(),A),
        {down,Timer,Started}=maps:get(analysis,B),
        {noreply,Up}=report_ms(<<"two">>,1,2000,Started+1,B),
        expect_response(3263),
        ?assertEqual(false,erlang:read_timer(Timer)),
        ?assertEqual({noreply,Up},ba_response_time:handle_info({timeout,Timer,response_analysis},Up))
    end) end).

adjustment_needs_a_ready_automatic_writer_and_fresh_reports_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Now=now_ms(),
        [begin
            {noreply,Next}=report_ms(<<"listener">>,1,2000,Rev,State),
            ?assertEqual(undefined,maps:get(analysis,Next)),
            expect_no_response()
        end || {Rev,State} <- [{Now,S#{ready := false}},{Now,S#{automatic := false}},
                               {Now,S#{writer := false}},{Now-13000,S}]]
    end) end).

%% A Device asks for a higher setting when its delay plus the margin is
%% above the Response time in force. The same cry is not repeated until the delay changes
%% by 25 ms or 6 s pass.
a_cry_for_help_is_sent_once_and_repeated_only_on_change_or_refresh_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S0) ->
        S=S0#{offset_ms := 150},
        A=local_report_ms(10,100,S),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(first_report_missing) end,
        B=local_report_ms(10,110,A),
        receive {'$gen_cast',{report,_,_}} -> error(stable_report_sent) after 0 -> ok end,
        C=local_report_ms(10,140,B),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(change_not_sent) end,
        {Mean,_,N}=maps:get(last_sent,C),
        _=local_report_ms(10,140,C#{last_sent := {Mean,erlang:monotonic_time(millisecond)-6000,N}}),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(refresh_not_sent) end
    end) after unregister(ba_watch) end.

%% With a Watch the cry goes up the neighbour it came through, once, merged with what is below it.
the_writer_counts_the_listeners_below_a_neighbour_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,Next}=ba_response_time:handle_cast({folded,<<"child">>,ba_fold:merge([ba_fold:batch(1,ns(800),Now),ba_fold:batch(1,ns(300),Now)])},S),
        Obs=maps:get(observations,Next),
        ?assertEqual(2,ba_observations:listeners(Obs)),
        {Slowest,_}=ba_observations:slowest(Obs,Now-1000),
        ?assert(Slowest>=ns(800)),
        %% Its path closing removes it.
        {noreply,Gone}=ba_response_time:handle_cast({forget_peer,<<"child">>},Next),
        ?assertEqual(0,ba_observations:listeners(maps:get(observations,Gone)))
    end).

%% The writer says in one record what the listeners add up to, once, and again only when it changes.
the_writer_publishes_what_the_listeners_add_up_to_test() ->
    true=register(ba_gossip,self()),
    try with_state(fun(S0) ->
        Now=erlang:system_time(millisecond),
        {noreply,S}=ba_response_time:handle_cast({folded,<<"child">>,ba_fold:merge([ba_fold:batch(1,ns(800),Now),ba_fold:batch(1,ns(300),Now)])},S0),
        A=ba_response_time:publish_delays(S),
        receive {'$gen_cast',{make,session,<<"delays">>,#{<<"listeners">> := 2,<<"slowest">> := Slowest}}} -> ?assert(Slowest>=800)
        after 100 -> error(no_delays) end,
        %% Unchanged, and too soon: nothing more.
        _=ba_response_time:publish_delays(A),
        receive {'$gen_cast',{make,session,<<"delays">>,_}} -> error(repeated) after 0 -> ok end,
        %% Only the writer says it.
        _=ba_response_time:publish_delays(S#{writer := false}),
        receive {'$gen_cast',{make,session,<<"delays">>,_}} -> error(not_the_writer) after 0 -> ok end
    end) after unregister(ba_gossip) end.

a_delay_below_the_setting_stays_quiet_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S0) ->
        S=S0#{offset_ms := 600},
        Quiet=local_report_ms(1,100,S),
        receive {'$gen_cast',{report,_,_}} -> error(report_sent_below_the_setting) after 0 -> ok end,
        ?assertNot(is_map_key(last_sent,Quiet)),
        _=local_report_ms(1,800,Quiet),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(cry_for_help_missing) end
    end) after unregister(ba_watch) end.

healthy_listener_reports_during_calibration_then_returns_to_quiet_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S0) ->
        S=S0#{writer := false,offset_ms := 500,calibration_until => erlang:monotonic_time(millisecond)+16000},
        ExpectedSum=ns(10*75),
        A=local_report_ms(10,75,S),
        receive {'$gen_cast',{report,10,ExpectedSum}} -> ok
        after 100 -> error(calibration_sample_missing) end,
        B=local_report_ms(10,75,A),
        receive {'$gen_cast',{report,_,_}} -> error(unbounded_calibration_report) after 0 -> ok end,
        {Mean,_,N}=maps:get(last_sent,B),
        C=local_report_ms(10,75,B#{last_sent := {Mean,erlang:monotonic_time(millisecond)-1000,N}}),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(fresh_calibration_sample_missing) end,
        _=local_report_ms(10,75,C#{calibration_until := erlang:monotonic_time(millisecond)-1,
            last_sent := {Mean,erlang:monotonic_time(millisecond)-7000,N}}),
        receive {'$gen_cast',{report,_,_}} -> error(healthy_report_after_calibration) after 0 -> ok end
    end) after unregister(ba_watch) end.

%% The choice itself keeps the Response time in force; the calculated value follows.
automatic_selection_always_writes_a_fresh_revision_at_the_response_time_in_force_test() ->
    graph(),
    true=register(ba_gossip,self()),
    try
        ?assertEqual(true,maps:get(news,ba_gossip_record:topic(<<"response_setting">>))),
        [begin
            S=#{state => authorized,id => <<"writer">>,session => binary:copy(<<"A">>,32),held => [<<"grant">>],
                settings => #{<<"response_setting">> => {1,#{<<"response_ms">> => Ms,<<"automatic">> => Auto}}}},
            {ok,Next}=ba_response_setting:select(#{<<"selection">> => <<"automatic">>},S),
            ?assertMatch({Ms,true,_,true},ba_response_setting:setting(Next)),
            receive {'$gen_cast',{make,session,<<"response_setting">>,#{<<"response_ms">> := Ms,<<"automatic">> := true},_}} -> ok
            after 100 -> error(automatic_was_not_recalibrated) end
        end || {Ms,Auto} <- [{350,false},{1500,true},{400,true}]]
    after unregister(ba_gossip),ungraph() end.

%% The delays are kept through every change; an adjustment does not start another one.
delays_are_kept_through_changes_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        {noreply,First}=report_ms(<<"listener">>,10,75,now_ms(),S0#{offset_ms := 350,warming := false}),
        [begin
            {noreply,Next}=ba_response_time:handle_cast({setting,{Ms,true,Rev,true},true,Percent},First),
            ?assertEqual([<<"listener">>],ba_observations:authors(maps:get(observations,Next))),
            ?assertEqual(Selected,maps:get(following,Next)=:=gathering)
        end || {Ms,Rev,Percent,Selected} <- [{480,1,100,false},{350,1,100,true},{480,1,50,true}]]
    end) end).

excess_is_strict_and_fixed_is_silent_test() ->
    true=register(ba_watch,self()),
    try with_state(fun(S0) ->
        S=S0#{writer := false,offset_ms := 1000},
        Fixed=S#{automatic := false,calibration_until => erlang:monotonic_time(millisecond)+1000},
        [local_report_ms(1,Ms,Fixed) || Ms <- [1,2000]],
        local_report_ms(1,150,S),
        receive {'$gen_cast',{report,_,_}} -> error(unexpected_report) after 0 -> ok end,
        local_report_ms(1,149,S),
        receive {'$gen_cast',{report,_,_}} -> ok after 100 -> error(no_excess) end
    end) after unregister(ba_watch) end.

%% A new parameter, and the moment the latest delays have arrived.
step(Revision,Percent,S) ->
    {noreply,Gathering}=ba_response_time:handle_cast({setting,{maps:get(offset_ms,S),true,Revision,true},true,Percent},S),
    expect_no_response(),
    ba_response_time:adjust(Gathering#{following := now}).

finish(Timer,S) ->
    _=erlang:cancel_timer(Timer),
    ba_response_time:handle_info({timeout,Timer,response_analysis},S).

now_ms() -> erlang:system_time(millisecond).

%% Older observations weigh less: a report one half-life (20 s) old counts half.
older_reports_weigh_less_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report_ms(<<"old">>,1,100,Now-20000,S),
        {noreply,_}=report_ms(<<"new">>,1,40,Now,S1),
        %% (0.5 x 100 + 1 x 40) / 1.5 = 60
        ?assertMatch(#{measured_ms := 60},ba_response_time:view())
    end).

%% A switching listener pauses its own reports. Reports from healthy
%% listeners still reach the Device that writes the setting.
network_switch_keeps_remote_measurements_test() ->
    with_state(fun(S) ->
        {noreply,Settling}=ba_response_time:handle_cast(network_changed,S#{writer := false}),
        {noreply,_}=report_ms(<<"remote">>,1,30,now_ms(),Settling),
        ?assertMatch(#{measured_ms := 30},ba_response_time:view())
    end).

playback_starts_and_stops_reporting_test() ->
    with_state(fun(S) ->
        {noreply,Playing}=ba_response_time:handle_cast({activity,self(),[<<"s">>],[<<"s">>],false},S),
        ?assertEqual(250,maps:get(i,maps:get(trickle,Playing))),
        ?assertNotEqual(undefined,maps:get(timer,Playing)),
        {noreply,Heard}=report_ms(<<"other">>,1,41,now_ms(),Playing),
        ?assertEqual(0,maps:get(c,maps:get(trickle,Heard))),
        {noreply,Stopped}=ba_response_time:handle_cast({activity,self(),[<<"s">>],[],false},Heard),
        ?assertMatch(#{trickle := undefined,timer := undefined},Stopped)
    end).

new_playback_keeps_the_existing_reporting_timer_test() ->
    with_state(fun(S) ->
        {noreply,Playing}=ba_response_time:handle_cast({activity,self(),[one],[one],false},S),
        Timer=maps:get(timer,Playing),
        {noreply,Remote}=ba_response_time:handle_cast({remote_playback,<<"peer">>,
            #{<<"playing">> => true,<<"failed">> => false,<<"started">> => true,<<"revision">> => 1}},Playing),
        ?assertMatch(#{timer := Timer,analysis := undefined},Remote),
        {noreply,Local}=ba_response_time:handle_cast({activity,self(),[one,two],[one,two],false},Remote),
        ?assertMatch(#{timer := Timer,analysis := undefined},Local),
        {noreply,_}=ba_response_time:handle_cast({activity,self(),[one,two],[],false},Local)
    end).

receiver_exit_stops_automatic_adjustment_test() ->
    with_state(fun(S) ->
        {noreply,S1}=ba_response_time:handle_cast({activity,self(),[],[],false},S),
        {Pid,Ref}=maps:get(receiver,S1),
        {noreply,S2}=ba_response_time:handle_info({'DOWN',Ref,process,Pid,normal},S1),
        ?assertMatch(#{receiver := undefined},S2),
        demonitor(Ref,[flush])
    end).

%% The setting is a Session record (PLAN 4d); no record yet means the default.
unchanged_response_writes_no_new_record_test() ->
    Default=ba_response_setting:default(),
    [begin
        S=#{state => authorized,id => <<"device">>,session => binary:copy(<<"A">>,32),held => Held,settings => #{}},
        ?assertEqual({reply,ok,S},ba_session:handle_call({response_time,#{<<"response_ms">> => Default}},undefined,S))
    end || Held <- [[<<"grant">>],[]]].

app_response_time_acknowledges_without_a_session_snapshot_test() ->
    Session=spawn(fun() ->
        receive
            {'$gen_call',From,{response_time,#{<<"selection">> := <<"automatic">>}}} ->
                gen_server:reply(From,ok)
        end
    end),
    true=register(ba_session,Session),
    try
        ?assertEqual(#{<<"error">> => null,<<"request_id">> => <<"offset-test">>},
            ba_device_api:request(#{<<"method">> => <<"offset">>,<<"offset_ms">> => <<"automatic">>,
                                    <<"ack_only">> => true,<<"request_id">> => <<"offset-test">>}))
    after exit(Session,kill) end.

ns(Ms) -> erlang:convert_time_unit(Ms,millisecond,nanosecond).

local_report_ms(Count,MeanMs,S) ->
    ba_response_time:report({Count,ns(Count*MeanMs)},S).

report_ms(Author,Count,MeanMs,Rev,S) ->
    Sum=ns(Count*MeanMs),
    ba_response_time:handle_cast({reported,Author,#{<<"count">> => Count,<<"sum_ns">> => Sum,<<"revision">> => Rev}},S).
expect_response(Ms) ->
    receive {'$gen_cast',{automatic_response_time,Ms,_}} -> ok
    after 0 -> ?assert(false) end.
expect_no_response() ->
    receive {'$gen_cast',{automatic_response_time,Request,_}} -> ?assertEqual(no_request,Request)
    after 0 -> ok end.
with_membership(F) ->
    true=register(ba_session,self()),
    try F() after unregister(ba_session) end.

with_state(F) ->
    Table=ets:new(ba_response_time,[named_table]),
    try F(#{observations => ba_observations:new(infinity),writer => true,requested => undefined,
        warming => true,following => undefined,analysis => undefined,revision => 0,
        playback_states => #{<<"peer">> => #{playing => true,failed => false,revision => 0}},settle_until => 0,
        offset_ms => 1500,automatic => true,margin => 100,ready => true,trickle => undefined,timer => undefined,
        receiver => undefined,active => [],started => [],failed => false,self => <<"local">>,
        revision_playback => 0,report_revision => 0})
    after ets:delete(Table) end.

%% A Bluetooth speaker's output correction (play 300 ms earlier) raises the
%% Response time this Device needs by as much; a negative one does not lower it.
output_correction_need_test() ->
    ?assertEqual({4,4*50000000+4*300000000},ba_response_time:with_correction({4,4*50000000},300)),
    ?assertEqual({4,200000000},ba_response_time:with_correction({4,200000000},-20)),
    ?assertEqual({0,0},ba_response_time:with_correction({0,0},300)),
    ?assert(ba_response_time:target(350000000,100) > 400).

%% The Session publishes its setting through the Device's local graph.
graph() ->
    case whereis(ba_local_graph) of
        undefined -> {ok,P}=ba_local_graph:start_link(),unlink(P),put(started_graph,P);
        _ -> ok
    end.
ungraph() ->
    case erase(started_graph) of undefined -> ok;P -> gen_server:stop(P) end.
