-module(ba_level_history_tests).
-include_lib("eunit/include/eunit.hrl").

range_test() ->
    M=#{peak_db => -12.1,rms_db => -20.5,meter_age_ms => 4,mix_gain_cdb => -200,limit_cdb => -31,volume_pct => 13,volume_cdb => -4105,muted => 0},
    L=#{speaker => M,broadcast => M,microphone => M},
    H=lists:foldl(fun(N,A) -> ba_level_history:append(A,N,L,#{delay_ms => 57,response_ms => 941}) end,ba_level_history:new(),lists:seq(1,51)),
    Q=#{<<"read">> => <<"levels">>,<<"from_ms">> => 2,<<"to_ms">> => 50},
    ok=ba_inspection:valid_read(Q),
    P=ba_level_history:page(H,2,50),
    Wire=ba_cose:encode(#{<<"ok">> => P}),
    ?assert(byte_size(Wire)=<720*32),
    {ok,#{<<"more">> := true,<<"samples">> := Rows}}=ba_inspection:check_reply(Q,ba_cose:decode(Wire)),
    ?assertEqual(lists:seq(2,49),[T || #{<<"at_ms">> := T} <- Rows]),
    ?assertMatch(#{<<"levels">> := #{<<"speaker">> := #{<<"limit_cdb">> := -31,<<"volume_cdb">> := -4105}}},hd(Rows)),
    ?assertMatch(#{<<"timing">> := #{<<"delay_ms">> := 57,<<"response_ms">> := 941}},hd(Rows)),
    ok=ba_level_history:validate(P#{<<"samples">> := [maps:remove(<<"timing">>,R) || R <- maps:get(<<"samples">>,P)]},2,50),
    Timed=fun(Timing) -> ba_level_history:validate(P#{<<"samples">> := [R#{<<"timing">> := Timing} || R <- maps:get(<<"samples">>,P)]},2,50) end,
    ok=Timed(#{<<"measured_by_a_newer_build">> => 1}),
    ?assertException(error,_,Timed(#{<<"delay_ms">> => <<"text">>})),
    ?assertMatch(#{<<"more">> := false,<<"samples">> := [#{<<"at_ms">> := 50}]},ba_level_history:page(H,50,50)),
    ?assertException(error,_,ba_inspection:valid_read(Q#{<<"from_ms">> := 51})),
    ?assertException(error,_,ba_level_history:validate(P,3,50)).

rolling_test() ->
    H=lists:foldl(fun(N,A) -> ba_level_history:append(A,N,#{},#{}) end,ba_level_history:new(),lists:seq(1,96001)),
    ?assertMatch(#{<<"dropped">> := 1,<<"oldest_ms">> := 2,<<"samples">> := [#{<<"levels">> := #{}}]},
        ba_level_history:page(H,0,2)).

strict_diagnostics_test() ->
    ba_test_consent:with(#{inspect => false},fun() ->
        Q=#{<<"read">> => <<"levels">>,<<"from_ms">> => 0,<<"to_ms">> => 10},
        ok=ba_device_config:preset(strict,#{}),
        %% No observer in this fixture. The request reached it without a prompt.
        ?assertEqual({error,unavailable},ba_inspection:answer_read(Q,<<"CLI">>)),
        ?assertEqual({error,waiting_for_approval},ba_inspection:read(
            #{<<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 32},<<"CLI">>)),
        ok=ba_device_config:policy(inspect,no,#{}),
        ?assertEqual({error,refused},ba_inspection:answer_read(Q,<<"CLI">>))
    end).

cli_test() ->
    Args=ba_cli_grammar:normalize(["inspect","levels","--deviceid","ABCD","--from-ms","10","--to-ms","20"]),
    ?assertMatch({ok,#{deviceid := "ABCD",from_ms := 10,to_ms := 20},_,_},
                 argparse:parse(Args,ba_cli:spec("."),#{progname => "beamaudio"})).
