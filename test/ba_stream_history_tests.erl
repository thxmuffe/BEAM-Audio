-module(ba_stream_history_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"00000000000000000000000000000001">>).

with_history(F) ->
    ba_session_scope:run(?S,fun() ->
        ok=ba_session_scope:init(),ok=ba_session_scope:enter(?S),
        {ok,P}=ba_stream_history:start_link(),
        try F(P) after gen_server:stop(P),ets:delete(ba_session_registry) end
    end).

page(Before) ->
    {ok,P}=ba_stream_history:page(Before),
    Q=#{<<"read">> => <<"streams">>,<<"before">> => Before},
    ok=ba_inspection:valid_read(Q),
    Wire=ba_cose:encode(#{<<"ok">> => P}),
    ?assert(byte_size(Wire)=<720*32),
    {ok,P}=ba_inspection:check_reply(Q,ba_cose:decode(Wire)),P.

sample(P,T,Callbacks,Change) ->
    Base=#{receiver_started_ns => 50,current_run_ms => 200+T,packets => 100+T,
        missing_frames => 0,jumps => 0,primary_changes => 0,standby_recovered => 0},
    gen_server:cast(P,{sample,{T,5000+T},self(),{Callbacks,T*1000000,12},#{7 => maps:merge(Base,Change)}}).

playback_test() -> with_history(fun(P) ->
    sample(P,0,20,#{}),
    gen_server:cast(P,{event,{200,5200},promote,confirmed_stall,#{ssrc => 7,conn => 1,next_conn => 2}}),
    #{<<"events">> := [Early]}=page(100),
    ?assertMatch(#{<<"playback">> := #{<<"status">> := <<"unknown">>}},Early),
    sample(P,1000,120,#{primary_changes => 1,standby_recovered => 4}),
    #{<<"events">> := [Resolved]}=page(100),
    ?assertMatch(#{<<"playback">> := #{<<"status">> := <<"continuous">>,<<"primary_changes">> := 1,
        <<"standby_recovered">> := 4,<<"from_ms">> := 5000,<<"to_ms">> := 6000}},Resolved),
    Wrap=fun(R) -> R#{<<"device">> => <<"A">>,<<"session">> => ?S,<<"history_id">> => <<"X">>} end,
    G=fun ba_stream_metrics:graph/1,
    Second=Resolved#{<<"seq">> := 2},
    ?assertMatch(#{<<"summary">> := #{<<"decisions">> := 2,<<"standby_recovered">> := 4,
        <<"playback_windows">> := #{<<"continuous">> := 1}}},G([Wrap(Resolved),Wrap(Second)])),
    ?assertEqual(G([Wrap(Resolved)]),G([G([Wrap(Early)]),G([Wrap(Resolved)]),Wrap(Early)]))
end).

disruption_test() -> with_history(fun(P) ->
    sample(P,0,10,#{}),
    Scenarios=[{1000,110,#{missing_frames => 64},<<"missing_frames">>},
        {2000,210,#{receiver_started_ns => 51},<<"unknown">>},
        {3000,310,#{receiver_started_ns => 51,jumps => 1},<<"timing_jump">>},
        {4000,310,#{receiver_started_ns => 51,jumps => 1},<<"callbacks_stalled">>},
        {8000,710,#{receiver_started_ns => 51,jumps => 1},<<"unknown">>}],
    [begin
        gen_server:cast(P,{event,{T-100,4900+T},switch,isolated_stall,#{ssrc => 7}}),
        sample(P,T,C,Delta),
        #{<<"events">> := [Row|_]}=page(100),
        ?assertEqual(Expected,maps:get(<<"status">>,maps:get(<<"playback">>,Row)))
    end || {T,C,Delta,Expected} <- Scenarios]
end).

optimizer_test() -> with_history(fun(_) ->
    {F,[]}=ba_stream_route:inputs(#{1 => 1,2 => 2},0,ba_stream_route:new(7)),
    Rows=[#{ssrc => 7,conn => 2,first_conn => 1,sequence => N,first_arrival_ns => N*4000000,
        first_timely => true,reason => <<"replay">>} || N <- lists:seq(1,16)],
    {Held,[{hold,2}]}=ba_stream_route:observe(Rows,0,F),
    {_,[{resume,2}]}=ba_stream_route:probe(Held,5000),
    ?assertMatch(#{<<"events">> := [#{<<"reason">> := <<"probe_due">>},
        #{<<"reason">> := <<"duplicate_run">>,<<"details">> := #{<<"samples">> := 16,
        <<"threshold">> := 16,<<"span_ns">> := 60000000,<<"window_ns">> := 250000000}}]},page(100))
end).

rolling_test() -> with_history(fun(_) ->
    [ba_stream_history:event(seek,find_feed,#{depth => 1}) || _ <- lists:seq(1,10001)],
    #{<<"events">> := Rows,<<"rolled">> := true,<<"more">> := true}=page(20000),
    ?assertEqual(20,length(Rows)),
    ?assertMatch(#{<<"events">> := [#{<<"seq">> := 9981}|_]},page(9982)),
    ?assertMatch(#{<<"events">> := []},page(2))
end).

cli_test() ->
    Args=ba_cli_grammar:normalize(["inspect","streams","--deviceid","ABCD"]),
    ?assertMatch({ok,#{deviceid := "ABCD"},_,_},argparse:parse(Args,ba_cli:spec("."),#{progname => "beamaudio"})).
