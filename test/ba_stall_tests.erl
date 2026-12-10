-module(ba_stall_tests).
-include_lib("eunit/include/eunit.hrl").
%% A stall is reported to chat as a debug line, naming what waited; normal
%% timings say nothing.

%% Registering links the caller to the Registry, so a stand-in chat registers and
%% forwards what it receives.
chat() ->
    {ok,Registry}='Elixir.Registry':start_link([{keys,unique},{name,ba_registry}]),
    Test=self(),
    Chat=spawn(fun() ->
        {ok,_}='Elixir.Registry':register(ba_registry,{scope,ba_chat},undefined),
        Test ! registered,
        (fun Loop() -> receive M -> Test ! M,Loop() end end)()
    end),
    receive registered -> ok end,
    {Registry,Chat}.
done({Registry,Chat}) -> unlink(Registry),exit(Chat,kill),ok=proc_lib:stop(Registry).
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

a_late_timer_means_every_process_waited_test() ->
    R=chat(),
    Now=erlang:monotonic_time(millisecond),
    {noreply,_}=ba_stall:handle_info({tick,Now-4000},0),
    ?assertMatch({_,_},binary:match(line(),<<"every process waited">>)),
    done(R).
