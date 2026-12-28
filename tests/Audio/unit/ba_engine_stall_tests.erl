-module(ba_engine_stall_tests).
-include_lib("eunit/include/eunit.hrl").
%% Graph-backed runtime notices stay out of chat. Engine-only diagnostics
%% retain their existing debug notice; normal timings say nothing.

chat() ->
    {global,Key}=swarm_session_scope:name(scope,swarm_chat),
    Test=self(),
    Pid=spawn(fun Loop() -> receive M -> Test!M,Loop() end end),
    yes=global:register_name(Key,Pid),
    {Key,Pid}.
done({Key,Pid}) -> global:unregister_name(Key),exit(Pid,kill).
line() -> receive {swarm_debug_notice,Line} -> Line after 200 -> none end.
counters(Render,Packet,Wait) -> #{render_gap_ms => Render,packet_gap_ms => Packet,report_wait_ms => Wait}.

normal_timings_say_nothing_test() ->
    R=chat(),
    ok=ba_audio_trace:engine_stall(counters(25,10,3)),
    ?assertEqual(none,line()),
    done(R).

late_engine_parts_are_named_test() ->
    R=chat(),
    ok=ba_audio_trace:engine_stall(counters(25,3800,3900)),
    ?assertEqual(<<"System: Audio engine waited: packet thread 3800 ms, engine report 3900 ms.">>,line()),
    done(R).

a_report_without_gaps_is_ignored_test() ->
    ?assertEqual(ok,ba_audio_trace:engine_stall(#{callbacks => 1})).
