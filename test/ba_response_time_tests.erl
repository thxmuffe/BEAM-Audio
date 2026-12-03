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
        {noreply,S3}=report(<<"a">>,1,90000000,Now+1,S2),
        ?assertMatch(#{measured_ms := 75,measurement_count := 4},ba_response_time:view()),
        ?assertEqual(3,maps:get(reports,S3))
    end).

%% Publishing adjusts to 2.5 times the mean, in both directions, once per value.
publishing_adjusts_once_per_new_value_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        S=S0#{offset_ms := 300},
        Now=erlang:system_time(millisecond),
        {noreply,S1}=activity([<<"microphone">>],S),
        {noreply,S2}=report(<<"a">>,1,45000000,Now,S1),
        expect_no_response(),  % one report is not enough
        {noreply,S3}=report(<<"b">>,1,45000000,Now,S2),
        expect_response(113),
        %% The same conclusion again asks nothing more.
        {noreply,S4}=report(<<"b">>,1,45000000,Now+1,S3),
        expect_no_response(),
        %% (45 + 45 + 2 x 10) / 4 = 27.5 ms -> 69 ms
        {noreply,_}=report(<<"c">>,2,20000000,Now,S4),
        expect_response(69)
    end) end).

%% A measurement that wanders a little moves nothing: up only beyond 10 %,
%% down only when a quarter less would do.
small_changes_keep_the_response_time_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        S=S0#{offset_ms := 450},
        Now=erlang:system_time(millisecond),
        {noreply,S1}=activity([<<"capture">>],S),
        %% 2.5 x 170 = 425 and 2.5 x 196 = 490: within 450 x [0.75, 1.1].
        [begin {noreply,_}=report(<<"b">>,1,Ns,Now,element(2,report(<<"a">>,1,Ns,Now,S1))),expect_no_response() end
            || Ns <- [170000000,196000000]],
        %% 2.5 x 200 = 500 > 495: raised at once.
        {noreply,_}=report(<<"b">>,1,200000000,Now,element(2,report(<<"a">>,1,200000000,Now,S1))),
        expect_response(500),
        %% 2.5 x 130 = 325 < 337.5: lowered.
        {noreply,_}=report(<<"b">>,1,130000000,Now,element(2,report(<<"a">>,1,130000000,Now,S1))),
        expect_response(325)
    end) end).

adjustment_needs_publishing_readiness_playback_and_automatic_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report(<<"a">>,1,45000000,Now,S),
        {noreply,Base}=report(<<"b">>,1,45000000,Now,S1),
        [ba_response_time:handle_cast({activity,self(),[],[],false,[<<"capture">>]},State)
            || State <- [Base#{ready := false},Base#{automatic := false},Base#{playback_states := #{}}]],
        expect_no_response(),
        %% Stopping every input cancels automatic changes.
        {noreply,_}=activity([],Base),
        expect_no_response()
    end) end).

adjustment_rounds_once_and_respects_the_limit_test() ->
    with_membership(fun() -> with_state(fun(S0) ->
        S=S0#{offset_ms := 300},
        Now=erlang:system_time(millisecond),
        {noreply,Base}=activity([<<"capture">>],S),
        {noreply,F1}=report(<<"a">>,5,227000000,Now,Base),{noreply,_}=report(<<"b">>,5,227000000,Now,F1),
        expect_response(114),
        {noreply,L1}=report(<<"a">>,1,2000000000,Now,Base),{noreply,_}=report(<<"b">>,1,2000000000,Now,L1),
        expect_response(5000)
    end) end).

%% Older observations weigh less: a report one half-life (20 s) old counts half.
older_reports_weigh_less_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,S1}=report(<<"old">>,1,100000000,Now-20000,S),
        {noreply,_}=report(<<"new">>,1,40000000,Now,S1),
        %% (0.5 x 100 + 1 x 40) / 1.5 = 60
        ?assertMatch(#{measured_ms := 60},ba_response_time:view())
    end).

%% A network switch is no reason to change the setting: reports made while
%% this Device's network settles are left out, and earlier ones still count.
network_switch_does_not_adjust_test() ->
    with_membership(fun() -> with_state(fun(S) ->
        {noreply,Before}=report(<<"before">>,1,40000000,erlang:system_time(millisecond)-1000,S),
        {noreply,Settling}=ba_response_time:handle_cast(network_changed,Before),
        {noreply,Spike}=report(<<"spike">>,1,3000000000,erlang:system_time(millisecond),Settling),
        ?assertEqual(maps:get(observations,Before),maps:get(observations,Spike)),
        {noreply,_}=activity([<<"capture">>],Spike),
        expect_no_response()
    end) end).

%% Playback starts Trickle reporting from its shortest interval and stops it
%% with the last stream; a similar report from another Device counts toward
%% skipping this Device's next one.
playback_starts_and_stops_reporting_test() ->
    with_state(fun(S) ->
        Now=erlang:system_time(millisecond),
        {noreply,Playing}=ba_response_time:handle_cast({activity,self(),[<<"s">>],[<<"s">>],false,[]},S),
        ?assertEqual(250,maps:get(i,maps:get(trickle,Playing))),
        ?assertNotEqual(undefined,maps:get(timer,Playing)),
        Mine=Playing#{reported := 40000000.0},
        {noreply,Heard}=report(<<"other">>,1,41000000,Now,Mine),
        ?assertEqual(1,maps:get(c,maps:get(trickle,Heard))),
        {noreply,Far}=report(<<"far">>,1,90000000,Now,Mine),
        ?assertEqual(0,maps:get(c,maps:get(trickle,Far))),
        {noreply,Stopped}=ba_response_time:handle_cast({activity,self(),[<<"s">>],[],false,[]},Heard),
        ?assertMatch(#{trickle := undefined,timer := undefined},Stopped)
    end).

receiver_exit_stops_automatic_adjustment_test() ->
    with_state(fun(S) ->
        {noreply,S1}=activity([<<"capture">>],S),
        {Pid,Ref}=maps:get(receiver,S1),
        {noreply,S2}=ba_response_time:handle_info({'DOWN',Ref,process,Pid,normal},S1),
        ?assertMatch(#{published := [],receiver := undefined},S2),
        demonitor(Ref,[flush])
    end).

%% The setting is a Session record (PLAN 4d); no record yet means the default.
unchanged_response_writes_no_new_record_test() ->
    Default=ba_response_time:default(),
    [begin
        S=#{state => authorized,id => <<"device">>,session => binary:copy(<<"A">>,32),held => Held,settings => #{}},
        ?assertEqual({reply,ok,S},ba_session:handle_call({response_time,#{<<"response_ms">> => Default}},undefined,S))
    end || Held <- [[<<"grant">>],[]]].

activity(Published,S) -> ba_response_time:handle_cast({activity,self(),[],[],false,Published},S).
report(Author,Count,Sum,Rev,S) ->
    ba_response_time:handle_cast({reported,Author,#{<<"count">> => Count,<<"sum_ns">> => Sum,<<"revision">> => Rev}},S).
expect_response(Ms) ->
    receive {'$gen_cast',{response_time,#{<<"response_ms">> := Ms}}} -> ok
    after 0 -> ?assert(false) end.
expect_no_response() ->
    receive {'$gen_cast',{response_time,Request}} -> ?assertEqual(no_request,Request)
    after 0 -> ok end.
with_membership(F) ->
    true=register(ba_session,self()),
    try F() after unregister(ba_session) end.

with_state(F) ->
    Table=ets:new(ba_response_time,[named_table]),
    try F(#{observations => ba_observations:new(16),reports => 0,reported => undefined,requested => undefined,
        playback_states => #{<<"peer">> => #{playing => true,failed => false,revision => 0}},settle_until => 0,
        offset_ms => 150,automatic => true,ready => true,published => [],trickle => undefined,timer => undefined,
        receiver => undefined,active => [],started => [],failed => false,self => <<"local">>,
        revision_playback => 0,report_revision => 0})
    after ets:delete(Table) end.
