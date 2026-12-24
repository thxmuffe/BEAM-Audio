-module(ba_join_history_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"00000000000000000000000000000001">>).
-define(T,<<"00000000000000000000000000000002">>).

with_history(F) ->
    {ok,P}=ba_join_history:start_link(),
    try ba_session_scope:run(?S,F) after gen_server:stop(P) end.

send(E) -> gen_server:cast(ba_join_history,E).
start(Session,Owner) -> send({start,Session,Owner,join,7,{100,1000}}).
count(N,Elapsed) -> send({count,?S,N,{100+Elapsed,1000+Elapsed}}).
page(Scope,Before) ->
    {ok,P}=ba_join_history:page(Scope,Before),
    Request=#{<<"read">> => <<"joins">>,<<"before">> => Before},
    ok=ba_inspection:valid_read(Request),
    Wire=ba_cose:encode(#{<<"ok">> => P}),
    ?assert(byte_size(Wire)=<720*32),
    {ok,P}=ba_inspection:check_reply(Request,ba_cose:decode(Wire)),P.

milestones_test() -> with_history(fun() ->
    start(?S,self()),count(3,10),count(4,20),count(2,30),count(8,50),count(5,60),
    #{<<"events">> := [R|_]}=page(?S,999),
    ?assertMatch(#{<<"half_ms">> := 20,<<"full_ms">> := 50,<<"count">> := 5},R),
    G=ba_join_metrics:from_reports(?S,#{<<"A">> => #{<<"audio_measurements">> => ba_join_history:measurements()}}),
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
    G=fun ba_join_metrics:graph/1,
    All=G([A,B,C,Later]),
    ?assertEqual(All,G([G([A,B]),G([B,C,Later]),G([C])])),
    ?assertMatch(#{<<"summary">> := #{<<"attempts">> := 3,<<"at_target">> := 1,
        <<"half_ms">> := #{<<"mean">> := 40.0},<<"full_ms">> := #{<<"missing">> := 2,<<"max">> := 42}}},All).

cli_test() ->
    Args=ba_cli_grammar:normalize(["inspect","joins","--deviceid","ABCD"]),
    ?assertMatch({ok,#{deviceid := "ABCD"},_,_},argparse:parse(Args,ba_cli:spec("."),#{progname => "beamaudio"})).

owner_down_test() -> with_history(fun() ->
    Parent=self(),
    {_,Ref}=spawn_monitor(fun() -> ba_session_scope:run(?S,fun() ->
        ba_join_history:started(join),
        ba_join_history:changed(?S,4),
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
    M=(ba_join_history:measurements())#{<<"speaker_start_ms">> => [#{<<"at_ms">> => 1200,<<"value">> => 90}]},
    Report=#{<<"at_us">> => 1300000,<<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],
        <<"media">> => [],<<"errors">> => [],<<"audio_measurements">> => M},
    Id=binary:copy(<<"A">>,64),
    {ok,Snap}=ba_connection_map:decode_report(ba_connection_map:encode_report(Report),Id,?S),
    {ok,#{join_graph := #{<<"summary">> := Summary}}}=ba_connection_map:merge([Snap]),
    ?assertMatch(#{<<"at_target">> := 1,<<"full_ms">> := #{<<"mean">> := 300.0}},Summary)
end).
