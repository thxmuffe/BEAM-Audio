-module(ba_stream_history_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"00000000000000000000000000000001">>).

with_history(F) ->
    swarm_session_scope:run(?S,fun() ->
        ok=swarm_session_scope:init(),ok=swarm_session_scope:enter(?S),
        {ok,P}=ba_stream_history:start_link(),
        try F(P) after gen_server:stop(P),ets:delete(swarm_session_registry) end
    end).

page(Before) ->
    {ok,P}=ba_stream_history:page(Before),
    Q=#{<<"read">> => <<"streams">>,<<"before">> => Before},
    ok=ba_inspection:valid_read(Q),
    Wire=swarm_cose:encode(#{<<"ok">> => P}),
    ?assert(byte_size(Wire)=<720*32),
    {ok,P}=ba_inspection:check_reply(Q,swarm_cose:decode(Wire)),P.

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
    #{<<"events">> := [_,Resolved]}=page(100),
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
        #{<<"events">> := Rows}=page(100),
        [Row|_]=[R || #{<<"action">> := <<"switch">>}=R <- Rows],
        ?assertEqual(Expected,maps:get(<<"status">>,maps:get(<<"playback">>,Row)))
    end || {T,C,Delta,Expected} <- Scenarios]
end).

%% Every received stream is measured, decision or not; the same state grows one row.
playback_runs_test() -> with_history(fun(P) ->
    At=fun(T,Change) -> sample(P,T,T div 10,Change) end,
    [At(T*1000,#{volume => 0.13}) || T <- lists:seq(0,70)],
    Lost=#{volume => 0.13,missing_frames => 480,late => 3},
    At(71000,Lost),At(72000,Lost),At(73000,Lost#{volume => 0.5}),
    #{<<"events">> := Rows}=page(100),
    Read=fun(#{<<"action">> := <<"playback">>,<<"details">> := #{<<"volume_pct">> := V},
               <<"playback">> := #{<<"status">> := K,<<"from_ms">> := F,<<"to_ms">> := To}}) -> {K,V,F-5000,To-5000} end,
    ?assertEqual([{<<"continuous">>,50,72000,73000},{<<"continuous">>,13,71000,72000},
        {<<"missing_frames">>,13,70000,71000},{<<"continuous">>,13,60000,70000},{<<"continuous">>,13,0,60000}],lists:map(Read,Rows)),
    Wrap=[R#{<<"device">> => <<"A">>,<<"session">> => ?S,<<"history_id">> => <<"X">>} || R <- Rows],
    G=ba_stream_metrics:graph(Wrap),
    ?assertMatch(#{<<"summary">> := #{<<"decisions">> := 0,<<"playback_missing_frames">> := 480,<<"playback_late">> := 3,
        <<"playback_ms">> := #{<<"continuous">> := 72000,<<"missing_frames">> := 1000}}},G),
    %% An earlier read of a row that has grown since never shortens it.
    Last=lists:last(Wrap),#{<<"playback">> := Play}=Last,
    Short=Last#{<<"playback">> := Play#{<<"to_ms">> := 6000,<<"duration_ms">> := 1000}},
    ?assertEqual(G,ba_stream_metrics:graph([Short|Wrap])),?assertEqual(G,ba_stream_metrics:graph(Wrap++[Short]))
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

slow_events_are_bounded_and_omissions_are_visible_test() -> with_history(fun(P) ->
    [gen_server:cast(P,{event,{1000,5000},runtime_stall,operation,
        #{module => <<"test">>,duration_ms => 300,queue_before => 500}}) || _ <- lists:seq(1,10)],
    #{<<"events">> := Rows,<<"runtime_stalls_omitted">> := 6}=page(99999),
    ?assertEqual(4,length(Rows)),
    gen_server:cast(P,{event,{2000,6000},runtime_stall,long_gc,#{duration_ms => 400}}),
    #{<<"events">> := [Latest|_],<<"runtime_stalls_omitted">> := 6}=page(99999),
    ?assertMatch(#{<<"details">> := #{<<"omitted">> := 6}},Latest),
    %% Ordinary stream decisions are never subject to this trace rate limit.
    gen_server:cast(P,{event,{2000,6000},switch,recovered,#{}}),
    #{<<"events">> := [#{<<"action">> := <<"switch">>}|_]}=page(99999)
end).
