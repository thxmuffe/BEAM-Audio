-module(ba_measurements_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1]).
init([]) -> {ok,{#{strategy => one_for_one,intensity => 1,period => 5},[]}}.

request(Action,More) -> ba_measurements:request(More#{<<"action">> => Action}).
fixture(F) -> ba_test_consent:with(#{inspect => true},fun() ->
    {ok,Sup}=supervisor:start_link({local,ba_device_sup},?MODULE,[]),unlink(Sup),
    try F() after
        Ref=monitor(process,Sup),exit(Sup,shutdown),receive {'DOWN',Ref,process,Sup,_} -> ok end
    end
end).

disabled_until_approved_and_stop_keeps_results_test() -> fixture(fun() ->
    ?assertEqual(undefined,whereis(ba_measurements)),
    ba_measurements:record(<<"ignored">>,#{count => 1}),
    {ok,#{state := not_started}}=request(<<"status">>,#{}),
    ?assertEqual(undefined,whereis(ba_measurements)),
    ok=ba_device_config:policy(inspect,ask,#{}),
    ?assertEqual({error,waiting_for_approval},request(<<"start">>,#{})),
    ?assertEqual(undefined,whereis(ba_measurements)),
    ok=ba_device_config:answer(inspect,true,#{}),
    {ok,#{id := Run}}=request(<<"start">>,#{<<"interval_ms">> => 10,<<"sources">> => [<<"runtime">>]}),
    {error,_}=request(<<"start">>,#{}),
    {ok,#{sequence := Marker}}=request(<<"record">>,#{<<"name">> => <<"calibration.reference">>,<<"value">> => #{<<"samples">> => 123}}),
    timer:sleep(55),
    {ok,#{state := stopped}}=request(<<"stop">>,#{}),
    ?assertNot(ba_measurements:enabled()),
    {ok,#{records := Rows,run := #{records := Count}}}=request(<<"read">>,#{<<"run">> => Run}),
    ?assert(Count>=3),
    ?assert(lists:any(fun(#{sequence := N,name := Name}) -> N=:=Marker andalso Name=:=<<"calibration.reference">> end,Rows)),
    Samples=[R || #{name := <<"sample">>}=R <- Rows],
    ?assert(length(Samples)>=2),
    [First,Second|_]=Samples,
    Due=fun(R) -> maps:get(scheduled_monotonic_us,maps:get(value,R)) end,
    ?assertEqual(0,(Due(Second)-Due(First)) rem 10000),
    ?assert(maps:is_key(<<"runtime">>,maps:get(value,First))),
    timer:sleep(25),ba_measurements:record(<<"ignored.after.stop">>,1),
    {ok,#{run := #{records := Count}}}=request(<<"read">>,#{}),
    {ok,#{records := [One],next := Cursor,eof := false}}=request(<<"read">>,#{<<"limit">> => 1}),
    ?assertEqual(maps:get(sequence,One),Cursor),
    {ok,#{records := [Two]}}=request(<<"read">>,#{<<"after">> => Cursor,<<"limit">> => 1}),
    ?assert(maps:get(sequence,Two)>Cursor),
    {ok,#{id := Other}}=request(<<"start">>,#{<<"sources">> => [<<"runtime">>]}),
    ?assertNotEqual(Run,Other),request(<<"stop">>,#{}),
    {ok,#{run := #{records := Count}}}=request(<<"read">>,#{<<"run">> => Run})
end).

revocation_stops_sampling_and_requires_new_start_test() -> fixture(fun() ->
    {ok,#{id := Run}}=request(<<"start">>,#{<<"interval_ms">> => 10,<<"sources">> => [<<"runtime">>]}),
    ok=ba_device_config:policy(inspect,no,#{}),
    ?assertNot(ba_measurements:enabled()),
    ?assertEqual({error,refused},request(<<"read">>,#{})),
    ok=ba_device_config:policy(inspect,always,#{}),
    {ok,#{state := stopped,runs := [#{id := Run,state := consent_revoked}]}}=request(<<"status">>,#{}),
    {error,_}=request(<<"record">>,#{<<"name">> => <<"not_recording">>,<<"value">> => 1})
end).

sampling_validation_and_runtime_lifetime_test() -> fixture(fun() ->
    [{error,_}=request(<<"start">>,Patch) || Patch <- [#{<<"interval_ms">> => 0},#{<<"sources">> => [<<"eval">>]}]],
    ?assertEqual(undefined,whereis(ba_measurements)),
    {ok,_}=request(<<"start">>,#{<<"sources">> => [<<"runtime">>]}),
    ok=supervisor:terminate_child(ba_device_sup,ba_measurements),
    ?assertEqual(undefined,ets:whereis(ba_measurements)),
    ?assertEqual(undefined,whereis(ba_measurements)),
    {ok,#{state := not_started,runs := []}}=request(<<"status">>,#{})
end).
