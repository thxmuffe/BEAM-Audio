-module(ba_level_history_tests).
-include_lib("eunit/include/eunit.hrl").

range_test() ->
    M=#{peak_db => -12.1,rms_db => -20.5,meter_age_ms => 4,mix_gain_cdb => -200,limit_cdb => -31,volume_pct => 13,volume_cdb => -4105,muted => 0,endpoint_peak_db => -12.34,output_ms => 700,
        output => #{name => <<"Speakers (Realtek(R) Audio)">>,kind => <<"speakers">>,enhancements => 1,effects => [<<"loudness equalizer">>]}},
    %% Only the speaker has a mix and an output.
    In=maps:with([peak_db,rms_db,meter_age_ms],M),
    Queues=#{<<"chat">> => 0,<<"session">> => 0,<<"stream">> => 1234,<<"graph">> => 0,<<"playback">> => 0},
    L=#{speaker => M,broadcast => In,microphone => In},
    Machine=maps:from_keys([cpu_pct,memory_pct,engine_cpu_pct,engine_mb,runtime_cpu_pct,runtime_mb,
        audio_in_kbps,audio_out_kbps,gossip_in_kbps,gossip_out_kbps],1234.56),
    %% A full load summary on every row exceeds the wire budget.
    Load=fun(3) -> undefined;(_) -> Machine end,
    H=lists:foldl(fun(N,A) -> ba_level_history:append(A,N,L,#{delay_ms => 57,response_ms => 941,queues => Queues,machine => Load(N)}) end,ba_level_history:new(),lists:seq(1,51)),
    Q=#{<<"read">> => <<"levels">>,<<"from_ms">> => 2,<<"to_ms">> => 50},
    ok=ba_inspection:valid_read(Q),
    P=ba_level_history:page(H,2,50),
    Wire=swarm_cose:encode(#{<<"ok">> => P}),
    ?assertEqual(true,byte_size(Wire)=<720*32 orelse byte_size(Wire)),
    {ok,#{<<"more">> := true,<<"samples">> := Rows}}=ba_inspection:check_reply(Q,swarm_cose:decode(Wire)),
    ?assert(length(Rows)<48),
    Next=maps:get(<<"at_ms">>,lists:last(Rows))+1,
    Rest=ba_level_history:page(H,Next,50),
    ?assert(swarm_reads:reply_fits(Rest)),
    ?assertEqual(lists:seq(2,50),[T || #{<<"at_ms">> := T} <- Rows++maps:get(<<"samples">>,Rest)]),
    ?assertMatch(#{<<"levels">> := #{<<"speaker">> := #{<<"limit_cdb">> := -31,<<"volume_cdb">> := -4105,<<"endpoint_peak_db">> := -12.34,<<"output_ms">> := 700}}},hd(Rows)),
    ?assertMatch(#{<<"timing">> := #{<<"delay_ms">> := 57,<<"response_ms">> := 941}},hd(Rows)),
    ?assertMatch(#{<<"queues">> := Queues,<<"machine">> := #{<<"cpu_pct">> := 1234.6}},hd(Rows)),
    ?assertNot(is_map_key(<<"machine">>,lists:nth(2,Rows))),
    ok=ba_level_history:validate(P#{<<"samples">> := [maps:remove(<<"timing">>,R) || R <- maps:get(<<"samples">>,P)]},2,50),
    Timed=fun(Timing) -> ba_level_history:validate(P#{<<"samples">> := [R#{<<"timing">> := Timing} || R <- maps:get(<<"samples">>,P)]},2,50) end,
    ok=Timed(#{<<"measured_by_a_newer_build">> => 1}),
    ?assertException(error,_,Timed(#{<<"delay_ms">> => <<"text">>})),
    ?assertMatch(#{<<"more">> := false,<<"samples">> := [#{<<"at_ms">> := 50}]},ba_level_history:page(H,50,50)),
    ?assertException(error,_,ba_inspection:valid_read(Q#{<<"from_ms">> := 51})),
    ?assertException(error,_,ba_level_history:validate(P,3,50)).

outputs_test() ->
    Speaker=fun(Output) -> #{speaker => #{peak_db => -12.0,output => Output}} end,
    Wired=#{name => <<"Speakers">>,kind => <<"speakers">>},
    Headset=#{name => <<"Headset">>,kind => <<"bluetooth">>,effects => []},
    Append=fun({At,Levels},H) -> ba_level_history:append(H,At,Levels,#{}) end,
    H=lists:foldl(Append,ba_level_history:new(),
        [{1,Speaker(Wired)},{2,Speaker(Wired)},{3,#{}},{4,Speaker(Headset)},{5,Speaker(Headset)},{6,Speaker(Wired)}]),
    Names=fun(From,To) ->
        P=ba_level_history:page(H,From,To),ok=ba_level_history:validate(P,From,To),
        [{At,Name} || #{<<"at_ms">> := At,<<"name">> := Name} <- maps:get(<<"outputs">>,P)] end,
    ?assertEqual([{1,<<"Speakers">>},{4,<<"Headset">>},{6,<<"Speakers">>}],Names(1,6)),
    ?assertEqual([{1,<<"Speakers">>}],Names(2,3)),
    ?assertEqual([{4,<<"Headset">>}],Names(5,5)),
    ?assertEqual([],Names(7,9)),
    %% No effects is a measurement; not told is not.
    #{<<"outputs">> := [Plain,Bare]}=P=ba_level_history:page(H,3,4),
    ?assertNot(maps:is_key(<<"effects">>,Plain)),
    ?assertMatch(#{<<"effects">> := []},Bare),
    ok=ba_level_history:validate(maps:remove(<<"outputs">>,P),3,4),
    ?assertException(error,_,ba_level_history:validate(P#{<<"outputs">> := [Bare#{<<"name">> := 1}]},3,4)).

rolling_test() ->
    H=lists:foldl(fun(N,A) -> ba_level_history:append(A,N,#{},#{}) end,ba_level_history:new(),lists:seq(1,2401)),
    ?assertMatch(#{<<"dropped">> := 1,<<"oldest_ms">> := 2,<<"samples">> := [#{<<"levels">> := #{}}]},
        ba_level_history:page(H,0,2)).

%% A quarter of an hour is 90 rows; a longer time or nonsense keeps the full limit.
hours_test() ->
    Dropped=fun(Hours) ->
        H=lists:foldl(fun(N,A) -> ba_level_history:append(A,N,#{},#{}) end,ba_level_history:new(Hours),lists:seq(1,91)),
        maps:get(<<"dropped">>,ba_level_history:page(H,0,2)) end,
    ?assertEqual([1,0,0,0],[Dropped(H) || H <- [0.25,1000,0,"1"]]).

strict_diagnostics_test() ->
    ba_test_consent:with(#{inspect => false},fun() ->
        Q=#{<<"read">> => <<"levels">>,<<"from_ms">> => 0,<<"to_ms">> => 10},
        ok=swarm_device_config:preset(strict,#{}),
        %% No observer in this fixture. The request reached it without a prompt.
        ?assertEqual({error,unavailable},ba_inspection:answer_read(Q,<<"CLI">>)),
        ?assertEqual({error,waiting_for_approval},ba_inspection:answer_read(
            #{<<"read">> => <<"inspect">>,<<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 32},<<"CLI">>)),
        ok=swarm_device_config:policy(inspect,no,#{}),
        ?assertEqual({error,refused},ba_inspection:answer_read(Q,<<"CLI">>))
    end).

cli_test() ->
    Args=ba_cli_grammar:normalize(["inspect","levels","--deviceid","ABCD","--from-ms","10","--to-ms","20"]),
    ?assertMatch({ok,#{deviceid := "ABCD",from_ms := 10,to_ms := 20},_,_},
                 argparse:parse(Args,ba_cli:spec("."),#{progname => "beamaudio"})).

%% A row stands for several readings: the worst of them.
the_worst_reading_is_kept_test() ->
    A={#{speaker => #{peak_db => -40.0}},#{delay_ms => 80,sync => #{sync_error_ms => -9.0},queues => #{chat => 2}}},
    B={#{speaker => #{peak_db => -96.0}},#{delay_ms => 60,sync => #{sync_error_ms => 3.0},queues => #{chat => 5}}},
    ?assertEqual({#{speaker => #{peak_db => -40.0}},#{delay_ms => 80,sync => #{sync_error_ms => -9.0},queues => #{chat => 5}}},
                 ba_level_history:worst(A,B)).

%% While all is well rows are only held; trouble writes the last minute and what follows.
levels_are_recorded_only_around_trouble_test() ->
    Row=fun(At) -> {At,#{speaker => #{peak_db => -12.0}},#{}} end,
    Times=fun(#{history := H}) -> [At || #{<<"at_ms">> := At} <- maps:get(<<"samples">>,ba_level_history:page(H,0,1000))] end,
    Quiet=lists:foldl(fun(At,S) -> ba_audio_observer:keep(Row(At),0,S) end,
                      #{history => ba_level_history:new()},lists:seq(1,8)),
    ?assertEqual([],Times(Quiet)),
    Closer=ba_audio_observer:closer_look(0,Quiet),
    ?assertEqual([3,4,5,6,7,8],Times(Closer)),
    Recording=ba_audio_observer:keep(Row(9),1000,Closer),
    ?assertEqual([3,4,5,6,7,8,9],Times(Recording)),
    ?assertEqual([3,4,5,6,7,8,9],Times(ba_audio_observer:keep(Row(10),400000,Recording))).

problem_window_test() ->
    S=#{history => ba_level_history:new()},
    {noreply,Seen}=ba_audio_observer:handle_cast({trouble,stall},S),
    ?assertMatch({reply,{<<"closer">>,#{<<"stall">> := 1}},_},ba_audio_observer:handle_call(problem,self(),Seen)),
    Old=Seen#{closer_until := erlang:monotonic_time(millisecond)-1},
    ?assertMatch({reply,{<<"ok">>,#{}},_},ba_audio_observer:handle_call(problem,self(),Old)).
