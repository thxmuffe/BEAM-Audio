-module(swarm_session_report_tests).
-include_lib("eunit/include/eunit.hrl").

run(From,To,Status,Missing) ->
    #{<<"action">> => <<"playback">>,<<"at_ms">> => From,<<"reason">> => Status,<<"details">> => #{<<"ssrc">> => 1},
      <<"playback">> => #{<<"from_ms">> => From,<<"to_ms">> => To,<<"status">> => Status,<<"missing_frames">> => Missing,
                          <<"late">> => 0,<<"jumps">> => 0,<<"packets">> => 9}}.

playback_test() ->
    Rows=[run(0,40000,<<"continuous">>,0),run(40000,42000,<<"missing_frames">>,7),run(43000,44000,<<"timing_jump">>,0),
          run(60000,61000,<<"missing_frames">>,1),run(61000,99000,<<"unknown">>,0)],
    P=ba_device_summary:playback(lists:reverse(Rows),0,100000),
    ?assertMatch(#{<<"measured_pct">> := 44.0,<<"missing_frames">> := 8,<<"missing_while_no_packets">> := 0,<<"faults_count">> := 2},P),
    %% Faults close to each other are one.
    ?assertMatch([#{<<"from_ms">> := 40000,<<"to_ms">> := 44000,<<"what">> := [<<"missing_frames">>,<<"timing_jump">>]},
                  #{<<"missing_frames">> := 1}],maps:get(<<"faults">>,P)),
    %% Nothing measured is unknown, not zero.
    ?assertMatch(#{<<"measured_pct">> := +0.0,<<"continuous_pct_of_measured">> := null,<<"missing_frames">> := null},
                 ba_device_summary:playback([lists:last(Rows)],0,100000)).

levels_test() ->
    Rows=[{At,#{<<"speaker_peak_db">> => Db,<<"volume_pct">> => null},#{<<"chat">> => 0,<<"stream">> => Q}} ||
        {At,Db,Q} <- [{1000,-30.0,0},{2000,-10.0,5},{3000,-20.04,5},{9000,-20.0,1}]],
    ?assertEqual(#{<<"measured_pct">> => 45.0,<<"values">> => #{<<"speaker_peak_db">> => [-30.0,-20.0,-10.0]},
                   <<"queues">> => #{<<"chat">> => 0,<<"stream">> => #{<<"max">> => 5,<<"at_ms">> => 2000}}},
                 ba_device_summary:levels(Rows,0,10000)).

joining_test() ->
    Row=fun(Seq,Attempt,Count,Ms) -> #{<<"seq">> => Seq,<<"attempt">> => Attempt,<<"count">> => Count,<<"elapsed_ms">> => Ms,
        <<"started_ms">> => 1,<<"target">> => 7,<<"half_ms">> => null,<<"full_ms">> => null} end,
    ?assertMatch(#{<<"first_neighbour_ms">> := 900},swarm_device_summary:joining([Row(5,3,2,950),Row(4,3,1,900),Row(3,3,0,0),Row(2,1,1,5)])),
    %% Its beginning is gone: unknown.
    ?assertMatch(#{<<"first_neighbour_ms">> := null},swarm_device_summary:joining([Row(4,3,1,900)])).

merge_test() ->
    P=ba_device_summary:playback([run(40000,42000,<<"missing_frames">>,7)],0,100000),
    V=#{<<"now">> => null,<<"join">> => #{<<"target">> => 7,<<"started_ms">> => 1000},<<"playback">> => P,<<"levels">> => null,<<"older_history_lost">> => [],
        <<"changes">> => ba_device_summary:changes([#{<<"at_ms">> => 5000,<<"action">> => <<"promote">>,<<"reason">> => <<"stalled">>,<<"details">> => #{}},
                                                    #{<<"at_ms">> => 4000,<<"action">> => <<"admit">>,<<"reason">> => <<"ok">>,<<"details">> => #{}}],0)},
    ok=ba_device_summary:validate(swarm_cose:decode(swarm_cose:encode(V))),
    ?assertException(error,_,ba_device_summary:validate(V#{<<"now">> := binary:copy(<<"a">>,20000)})),
    D=fun(N) -> #{name => N,id => N} end,
    R=swarm_session_report:finish(swarm_session_report:part([{D(<<"Calm">>),{ok,V#{<<"playback">> := ba_device_summary:playback([],0,1)}}},{D(<<"Bad">>),{ok,V}},
                               {D(<<"Gone">>),{error,timeout}}]),3,0,100000),
    ?assertMatch(#{devices := [#{name := <<"Bad">>,<<"changes">> := 1,<<"join">> := #{<<"target">> := 7,<<"most_possible">> := 2,<<"started">> := _}},#{name := <<"Calm">>}],
                   not_answered := [#{name := <<"Gone">>,error := timeout}],faults_left_out := 0,changes_left_out := 0,
                   faults := [#{<<"device">> := <<"Bad">>,<<"from">> := _,<<"missing_frames">> := 7}]},R),
    ?assertMatch(#{expected_devices := null,discovered_devices := 3,
                   devices_requested := 3,devices_answered := 2},maps:get(coverage,R)),
    ?assert(is_binary(iolist_to_binary(json:encode(R)))),
    ok=ba_inspection:valid_read(#{<<"read">> => <<"summary">>,<<"from_ms">> => 1,<<"to_ms">> => 2}),
    ?assertEqual({error,invalid_request},swarm_session_report:collect(#{<<"minutes">> => 121})).

summary_workers_end_with_their_collector_test() ->
    Test=self(),
    Collector=spawn(fun() -> swarm_session_report:parallel(fun(_) ->
        Test!{summary_worker,self()},receive wait -> {ok,#{}} end
    end,[#{id => <<"a">>},#{id => <<"b">>}]) end),
    Workers=[receive {summary_worker,P} -> {P,monitor(process,P)} after 1000 -> error(no_worker) end || _ <- [1,2]],
    exit(Collector,kill),
    [receive {'DOWN',Ref,process,P,killed} -> ok after 1000 -> error(worker_survived) end || {P,Ref} <- Workers].

summary_parallel_answers_are_preserved_test() ->
    D=#{id => <<"a">>},
    ?assertEqual([{D,{ok,42}}],swarm_session_report:parallel(fun(_) -> {ok,42} end,[D])).

%% However the Devices are split among helpers, the report is the direct one.
parts_add_up_to_the_direct_report_test() ->
    Answer=fun(N) ->
        Rows=[run(1000*N,1000*N+500,<<"missing_frames">>,N rem 5)],
        {ok,#{<<"now">> => null,<<"join">> => null,<<"levels">> => null,<<"older_history_lost">> => [],
              <<"playback">> => ba_device_summary:playback(Rows,0,100000),
              <<"changes">> => ba_device_summary:changes([#{<<"at_ms">> => 1+N rem 7,<<"action">> => <<"promote">>,
                                                           <<"reason">> => <<"stalled">>,<<"details">> => #{}}],0)}}
    end,
    Device=fun(N) -> Id=integer_to_binary(1000+N),#{name => Id,id => Id} end,
    Answers=[{Device(N),case N rem 11 of 0 -> {error,timeout};_ -> Answer(N) end} || N <- lists:seq(1,90)],
    Direct=swarm_session_report:finish(swarm_session_report:part(Answers),90,0,100000),
    Parts=fun(Sizes) ->
        {Split,[]}=lists:mapfoldl(fun(Size,Left) -> lists:split(Size,Left) end,lists:reverse(Answers),Sizes),
        swarm_session_report:finish(swarm_session_report:combine([swarm_session_report:part(P) || P <- Split]),90,0,100000)
    end,
    ?assertEqual(Direct,Parts([32,32,26])),
    ?assertEqual(Direct,Parts([1,0,89])),
    ?assertMatch(#{devices_answered := 82,devices_left_out := 66,not_answered_count := 8,faults_left_out := 52,changes_left_out := 52},Direct).

%% Reads past what may run at once would be refused as busy, so none are started.
summary_asks_every_device_a_few_at_a_time_test() ->
    Test=self(),Devices=[#{id => N} || N <- lists:seq(1,8)],
    spawn(fun() -> Test!{summary_done,swarm_session_report:parallel(fun(_) ->
        Test!{summary_asking,self()},receive go -> {ok,#{}} end
    end,Devices)} end),
    Asking=fun() -> receive {summary_asking,P} -> P after 1000 -> error(no_ask) end end,
    First=[Asking() || _ <- lists:seq(1,3)],
    receive {summary_asking,_} -> error(too_many) after 50 -> ok end,
    Last=lists:foldl(fun(_,[P|Rest]) -> P!go,Rest++[Asking()] end,First,lists:seq(4,8)),
    [P!go || P <- Last],
    receive {summary_done,Answers} -> ?assertEqual(8,length(Answers)) after 1000 -> error(not_done) end.

slow_operation_details_are_kept_in_summary_test() ->
    D=#{<<"module">> => <<"swarm_reads">>,<<"function">> => <<"read">>,
        <<"duration_ms">> => 900,<<"queue_before">> => 500},
    Row=#{<<"action">> => <<"runtime_stall">>,<<"reason">> => <<"operation">>,
          <<"at_ms">> => 1000,<<"details">> => D},
    ?assertMatch(#{<<"count">> := 1,<<"latest">> := [#{<<"details">> := D}]},
                 ba_device_summary:changes([Row],0)).
