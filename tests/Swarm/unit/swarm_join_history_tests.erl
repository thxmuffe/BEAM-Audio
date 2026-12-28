-module(swarm_join_history_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"00000000000000000000000000000001">>).
-define(T,<<"00000000000000000000000000000002">>).

with_history(F) ->
    {ok,P}=swarm_join_history:start_link(),
    try swarm_session_scope:run(?S,F) after gen_server:stop(P) end.

send(E) -> gen_server:cast(swarm_join_history,E).
start(Session,Owner) -> send({start,Session,Owner,join,7,{100,1000}}).
count(N,Elapsed) -> send({count,?S,N,{100+Elapsed,1000+Elapsed}}).
page(Scope,Before) ->
    {ok,P}=swarm_join_history:page(Scope,Before),
    Request=#{<<"read">> => <<"joins">>,<<"before">> => Before},
    ok=swarm_inspection:valid_joins(Request),
    Wire=swarm_cose:encode(#{<<"ok">> => P}),
    ?assert(byte_size(Wire)=<720*32),
    {ok,P}=swarm_inspection:check_joins(Request,swarm_cose:decode(Wire)),P.

milestones_test() -> with_history(fun() ->
    start(?S,self()),count(3,10),count(4,20),count(2,30),count(8,50),count(5,60),
    #{<<"events">> := [R|_]}=page(?S,999),
    ?assertMatch(#{<<"half_ms">> := 20,<<"full_ms">> := 50,<<"count">> := 5},R),
    G=swarm_join_metrics:from_reports(?S,#{<<"A">> => #{<<"audio_measurements">> => swarm_join_history:measurements()}}),
    ?assertEqual([maps:remove(<<"event">>,R#{<<"device">> => <<"A">>})],maps:get(<<"observations">>,G)),
    send({stop,?S,self(),leave,{170,1070}}),
    start(?T,self()),start(?S,self()),
    #{<<"events">> := [Latest,Left|Rest]}=page(?S,999),
    ?assertMatch(#{<<"half_ms">> := null,<<"full_ms">> := null},Latest),
    ?assertMatch(#{<<"event">> := <<"leave">>,<<"elapsed_ms">> := 70},Left),
    ?assertEqual(6,length(Rest)),
    ?assertEqual(9,length(maps:get(<<"events">>,page(all,999))))
end).

pagination_test() -> with_history(fun() ->
    start(?S,self()),[count(N rem 8,N) || N <- lists:seq(1,10000)],
    #{<<"more">> := true,<<"rolled">> := true,<<"events">> := P}=page(?S,20000),
    ?assertEqual(48,length(P)),
    #{<<"events">> := [Next|_]}=page(?S,maps:get(<<"seq">>,lists:last(P))),
    ?assertEqual(9953,maps:get(<<"seq">>,Next)),
    ?assertMatch(#{<<"events">> := []},page(?S,2))
end).

recursive_test() ->
    Row=fun(D,T) -> #{<<"session">> => ?S,<<"device">> => D,<<"started_ms">> => 10,
        <<"attempt">> => 1,<<"seq">> => 1,<<"target">> => 7,<<"count">> => 4,
        <<"half_ms">> => T,<<"full_ms">> => null} end,
    A=Row(<<"A">>,10),B=Row(<<"B">>,20),C=Row(<<"C">>,90),
    Later=B#{<<"seq">> := 2,<<"count">> := 7,<<"full_ms">> := 42},
    G=fun swarm_join_metrics:graph/1,
    All=G([A,B,C,Later]),
    ?assertEqual(All,G([G([A,B]),G([B,C,Later]),G([C])])),
    ?assertMatch(#{<<"summary">> := #{<<"attempts">> := 3,<<"at_target">> := 1,
        <<"half_ms">> := #{<<"mean">> := 40.0},<<"full_ms">> := #{<<"missing">> := 2,<<"max">> := 42}}},All).

cli_test() ->
    Args=ba_cli_grammar:normalize(["inspect","joins","--deviceid","ABCD"]),
    ?assertMatch({ok,#{deviceid := "ABCD"},_,_},argparse:parse(Args,ba_cli:spec("."),#{progname => "beamaudio"})).

owner_down_test() -> with_history(fun() ->
    Parent=self(),
    {_,Ref}=spawn_monitor(fun() -> swarm_session_scope:run(?S,fun() ->
        swarm_join_history:started(join),
        swarm_join_history:changed(?S,4),
        _=page(?S,999),
        Parent ! observed
    end) end),
    receive observed -> ok after 1000 -> error(no_start) end,
    receive {'DOWN',Ref,process,_,normal} -> ok after 1000 -> error(no_exit) end,
    await_down(50)
end).

await_down(0) -> error(missing_owner_down);
await_down(N) ->
    case page(?S,999) of
        #{<<"events">> := [#{<<"event">> := <<"owner_down">>,<<"count">> := 0},
                            #{<<"event">> := <<"neighbours">>},#{<<"event">> := <<"join">>}]} -> ok;
        _ -> receive after 5 -> await_down(N-1) end
    end.

graph_wire_test() -> with_history(fun() ->
    start(?S,self()),count(7,300),_=page(?S,999),
    M=(swarm_join_history:measurements())#{<<"speaker_start_ms">> => [#{<<"at_ms">> => 1200,<<"value">> => 90}]},
    Report=#{<<"at_us">> => 1300000,<<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],
        <<"media">> => [],<<"errors">> => [],<<"audio_measurements">> => M},
    Id=binary:copy(<<"A">>,64),
    {ok,Snap}=ba_device_report:decode(ba_device_report:encode(Report),Id,?S),
    {ok,#{join_graph := #{<<"summary">> := Summary}}}=ba_connection_map:merge([Snap]),
    ?assertMatch(#{<<"at_target">> := 1,<<"full_ms">> := #{<<"mean">> := 300.0}},Summary)
end).

incremental_cursor_returns_only_new_events_test() -> with_history(fun() ->
    start(?S,self()),count(4,20),
    #{<<"history_id">> := H,<<"events">> := [Last|_]}=page(?S,99999),
    After=maps:get(<<"seq">>,Last),
    {ok,Empty}=swarm_join_history:page(?S,99999,After,H),
    ?assertMatch(#{<<"events">> := [],<<"more">> := false,<<"after_seq">> := After},Empty),
    count(7,30),
    {ok,Delta}=swarm_join_history:page(?S,99999,After,H),
    ?assertMatch(#{<<"events">> := [#{<<"count">> := 7}],<<"more">> := false},Delta),
    Read=#{<<"read">> => <<"joins">>,<<"before">> => 99999,<<"after_seq">> => After,<<"history_id">> => H},
    ok=swarm_inspection:valid_joins(Read),
    ?assertEqual({ok,Delta},swarm_inspection:check_joins(Read,#{<<"ok">> => Delta})),
    ?assertException(error,_,swarm_inspection:check_joins(Read,#{<<"ok">> => Delta#{<<"after_seq">> := After+1}}))
end).

old_generation_cursor_restarts_from_retained_history_test() -> with_history(fun() ->
    start(?S,self()),count(4,20),
    {ok,P}=swarm_join_history:page(?S,99999,99998,<<"FFFFFFFFFFFFFFFF">>),
    ?assertMatch(#{<<"after_seq">> := 0,<<"events">> := [_,_]},P)
end).

incremental_pagination_keeps_session_scope_test() -> with_history(fun() ->
    start(?S,self()),
    #{<<"history_id">> := H}=page(?S,99999),
    [count(N rem 8,N) || N <- lists:seq(1,60)],start(?T,self()),
    {ok,First}=swarm_join_history:page(?S,99999,1,H),
    ?assertEqual(48,length(maps:get(<<"events">>,First))),
    ?assertEqual(true,maps:get(<<"more">>,First)),
    Before=maps:get(<<"seq">>,lists:last(maps:get(<<"events">>,First))),
    {ok,Second}=swarm_join_history:page(?S,Before,1,H),
    ?assertEqual(12,length(maps:get(<<"events">>,Second))),
    ?assertEqual(false,maps:get(<<"more">>,Second)),
    [?assertEqual(?S,maps:get(<<"session">>,R)) || R <- maps:get(<<"events">>,First)++maps:get(<<"events">>,Second)]
end).
