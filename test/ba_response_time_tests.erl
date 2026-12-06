-module(ba_response_time_tests).
-include_lib("eunit/include/eunit.hrl").

response_time_limit_test() ->
    ?assertEqual(ok,ba_response_time:valid(5000)),
    ?assertEqual({error,invalid_response_time},ba_response_time:valid(5001)).

%% Each Device counts once, with its newest batch; batches weigh by their size.
each_device_counts_once_with_its_newest_batch_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report(<<"a">>,1,30000000,Now,S),
        {noreply,S2}=report(<<"b">>,3,210000000,Now,S1),
        ?assertMatch(#{measured_ms := 60,measurement_count := 4},ba_response_time:view()),
        %% The same report by another route, or an older one, changes nothing.
        ?assertEqual({noreply,S2},report(<<"a">>,1,30000000,Now,S2)),
        {noreply,_}=report(<<"a">>,1,90000000,Now+1,S2),
        ?assertMatch(#{measured_ms := 75,measurement_count := 4},ba_response_time:view()),
        ?assertMatch(#{<<"a">> := #{reported_delay_ms := 90},<<"b">> := #{reported_delay_ms := 70}},
                     ba_response_time:delay_reports())
    end).

warmup_uses_the_slowest_listener_after_five_seconds_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,S1}=report(<<"slow">>,1,170000000,now_ms(),S),
        {warmup,Timer,Started}=maps:get(analysis,S1),
        {noreply,S2}=report(<<"slow">>,1,228000000,Started+1,S1),
        {noreply,S3}=report(<<"fast">>,100,1000000000,Started+1,S2),
        ?assertEqual({warmup,Timer,Started},maps:get(analysis,S3)),
        ?assert(erlang:read_timer(Timer)>4000),
        expect_no_response(),
        finish(Timer,S3),
        expect_response(456)
    end) end).

increase_interrupts_decrease_and_settles_without_restarting_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        S=S0#{offset_ms := 450,warming := false},
        {noreply,Down}=report(<<"listener">>,1,100000000,now_ms(),S),
        {down,DownTimer,Started}=maps:get(analysis,Down),
        expect_no_response(),
        {noreply,Up}=report(<<"listener">>,1,350000000,Started+1,Down),
        expect_response(602),
        {{up,653},UpTimer,UpStarted}=maps:get(analysis,Up),
        ?assertEqual(false,erlang:read_timer(DownTimer)),
        ?assertEqual({noreply,Up},ba_response_time:handle_info({timeout,DownTimer,response_analysis},Up)),
        {noreply,Ack}=ba_response_time:handle_cast({setting,{602,true,1,true},true},Up),
        {noreply,Next}=report(<<"listener">>,1,330000000,UpStarted+2,Ack),
        ?assertEqual({{up,653},UpTimer,UpStarted},maps:get(analysis,Next)),
        expect_no_response(),
        finish(UpTimer,Next),
        expect_response(622)
    end) end).

decrease_needs_ten_seconds_and_a_fresh_report_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        S=S0#{warming := false},
        {noreply,Down}=report(<<"listener">>,1,100000000,now_ms(),S),
        {down,Timer,Started}=maps:get(analysis,Down),
        ?assert(erlang:read_timer(Timer)>9000),
        expect_no_response(),
        {noreply,Next}=report(<<"listener">>,1,120000000,Started+1,Down),
        finish(Timer,Next),
        expect_response(400)
    end) end).

adjustment_needs_a_ready_automatic_writer_and_fresh_reports_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Now=now_ms(),
        [begin
            {noreply,Next}=report(<<"listener">>,1,2000000000,Rev,State),
            ?assertEqual(undefined,maps:get(analysis,Next)),
            expect_no_response()
        end || {Rev,State} <- [{Now,S#{ready := false}},{Now,S#{automatic := false}},
                               {Now,S#{writer := false}},{Now-13000,S}]]
    end) end).

stable_measurements_are_coalesced_but_changes_and_refresh_are_sent_test() ->
    true=register(ba_gossip,self()),
    try with_state(fun(S) ->
        A=ba_response_time:report({10,1000000000},S),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(first_report_missing) end,
        B=ba_response_time:report({10,1000000000},A),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(warmup_report_missing) end,
        C=ba_response_time:report({10,1100000000},B),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> error(stable_report_sent) after 0 -> ok end,
        D=ba_response_time:report({10,1400000000},C),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(change_not_sent) end,
        {Mean,_,N}=maps:get(last_sent,D),
        _=ba_response_time:report({10,1400000000},D#{last_sent := {Mean,erlang:monotonic_time(millisecond)-6000,N}}),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(refresh_not_sent) end
    end) after unregister(ba_gossip) end.

a_device_clearly_faster_than_a_recent_report_stays_quiet_test() ->
    true=register(ba_gossip,self()),
    try with_state(fun(S) ->
        {noreply,Heard}=report(<<"slow">>,1,300000000,now_ms(),S#{writer := false}),
        Fast=ba_response_time:report({1,100000000},Heard),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> error(fast_report_sent) after 0 -> ok end,
        ?assertNot(is_map_key(last_sent,Fast)),
        _=ba_response_time:report({1,290000000},Fast),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(close_report_missing) end,
        {noreply,Stale}=report(<<"slow">>,1,300000000,now_ms()-13000,S#{writer := false}),
        _=ba_response_time:report({1,100000000},Stale),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(report_after_stale_missing) end
    end) after unregister(ba_gossip) end.

two_second_delay_settles_under_three_seconds_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,Up}=report(<<"listener">>,1,2000000000,now_ms(),S),
        expect_response(1860),
        {{up,2719},Timer,Started}=maps:get(analysis,Up),
        {noreply,Next}=report(<<"listener">>,1,2000000000,Started+1,Up),
        finish(Timer,Next),
        expect_response(2719)
    end) end).

finish(Timer,S) ->
    _=erlang:cancel_timer(Timer),
    ba_response_time:handle_info({timeout,Timer,response_analysis},S).

now_ms() -> erlang:system_time(millisecond).

%% Older observations weigh less: a report one half-life (20 s) old counts half.
older_reports_weigh_less_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report(<<"old">>,1,100000000,Now-20000,S),
        {noreply,_}=report(<<"new">>,1,40000000,Now,S1),
        %% (0.5 x 100 + 1 x 40) / 1.5 = 60
        ?assertMatch(#{measured_ms := 60},ba_response_time:view())
    end).

%% A switching listener pauses its own reports. Reports from healthy
%% listeners still reach the Device that writes the setting.
network_switch_keeps_remote_measurements_test() ->
    with_state(fun(S) ->
        {noreply,Settling}=ba_response_time:handle_cast(network_changed,S#{writer := false}),
        {noreply,_}=report(<<"remote">>,1,30000000,now_ms(),Settling),
        ?assertMatch(#{measured_ms := 30},ba_response_time:view())
    end).

playback_starts_and_stops_reporting_test() ->
    with_state(fun(S) ->
        {noreply,Playing}=ba_response_time:handle_cast({activity,self(),[<<"s">>],[<<"s">>],false},S),
        ?assertEqual(250,maps:get(i,maps:get(trickle,Playing))),
        ?assertNotEqual(undefined,maps:get(timer,Playing)),
        {noreply,Heard}=report(<<"other">>,1,41000000,now_ms(),Playing),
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
    Default=ba_response_time:default(),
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

report(Author,Count,Sum,Rev,S) ->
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
        warming => true,analysis => undefined,revision => 0,
        playback_states => #{<<"peer">> => #{playing => true,failed => false,revision => 0}},settle_until => 0,
        offset_ms => 1500,automatic => true,ready => true,trickle => undefined,timer => undefined,
        receiver => undefined,active => [],started => [],failed => false,self => <<"local">>,
        revision_playback => 0,report_revision => 0})
    after ets:delete(Table) end.
