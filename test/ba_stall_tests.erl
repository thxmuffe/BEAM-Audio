-module(ba_stall_tests).
-include_lib("eunit/include/eunit.hrl").
%% A stall is reported to chat as a debug line, naming what waited; normal
%% timings say nothing.

chat() ->
    {global,Key}=ba_session_scope:name(scope,ba_chat),
    yes=global:register_name(Key,self()),
    Key.
done(Key) -> global:unregister_name(Key).
line() -> receive {ba_debug_notice,Line} -> Line after 200 -> none end.
counters(Render,Packet,Wait) -> #{render_gap_ms => Render,packet_gap_ms => Packet,report_wait_ms => Wait}.

normal_timings_say_nothing_test() ->
    R=chat(),
    ok=ba_stall:engine(counters(25,10,3)),
    ?assertEqual(none,line()),
    done(R).

late_engine_parts_are_named_test() ->
    R=chat(),
    ok=ba_stall:engine(counters(25,3800,3900)),
    ?assertEqual(<<"System: Audio engine waited: packet thread 3800 ms, engine report 3900 ms.">>,line()),
    done(R).

a_report_without_gaps_is_ignored_test() ->
    ?assertEqual(ok,ba_stall:engine(#{callbacks => 1})).

a_long_running_process_is_named_by_module_test() ->
    R=chat(),
    {noreply,_}=ba_stall:handle_info({monitor,self(),long_schedule,[{timeout,3900}]},0),
    Line=line(),
    ?assertMatch({_,_},binary:match(Line,<<"ran without a break for 3900 ms">>)),
    done(R).

a_late_timer_is_not_proof_all_processes_waited_test() ->
    R=chat(),
    Now=erlang:monotonic_time(millisecond),
    {noreply,_}=ba_stall:handle_info({tick,Now-4000},0),
    Line=line(),
    ?assertMatch({_,_},binary:match(Line,<<"timer ran">>)),
    ?assertEqual(nomatch,binary:match(Line,<<"every process waited">>)),
    done(R).

with_graph(F) ->
    {global,Key}=ba_session_scope:name(slow_test,ba_stream_history),
    yes=global:register_name(Key,self()),
    try ba_session_scope:run(slow_test,F) after global:unregister_name(Key) end.
slow_event() ->
    receive {'$gen_cast',{event,_,runtime_stall,Reason,Details}} -> {Reason,Details}
    after 1000 -> error(no_slow_event) end.

fast_calls_preserve_results_without_graph_events_test() -> with_graph(fun() ->
    ?assertEqual({ok,42},ba_stall:measure({test_module,test_function,1},fun() -> {ok,42} end)),
    receive {'$gen_cast',{event,_,runtime_stall,_,_}} -> error(unexpected_event) after 0 -> ok end
end).

slow_calls_record_timing_without_arguments_or_results_test() -> with_graph(fun() ->
    ?assertEqual(secret_result,ba_stall:measure({test_module,test_function,1},fun() ->
        receive after 260 -> secret_result end
    end)),
    {operation,D}=slow_event(),
    ?assertMatch(#{module := <<"test_module">>,function := <<"test_function">>,arity := 1,
                   session_specific := true,started_estimated := false},D),
    ?assert(maps:get(duration_ms,D)>=250),
    ?assertNot(maps:is_key(result,D)),?assertNot(maps:is_key(arguments,D))
end).

slow_exceptions_keep_the_original_failure_test() -> with_graph(fun() ->
    ?assertError(expected_failure,ba_stall:measure({test_module,test_function,0},fun() ->
        receive after 260 -> error(expected_failure) end
    end)),
    ?assertMatch({operation,#{duration_ms := _}},slow_event())
end).

runtime_notice_includes_gc_metadata_test() -> with_graph(fun() ->
    {noreply,0}=ba_stall:handle_info({monitor,self(),long_gc,[{timeout,500}]},0),
    ?assertMatch({long_gc,#{duration_ms := 500,started_estimated := true}},slow_event())
end).
