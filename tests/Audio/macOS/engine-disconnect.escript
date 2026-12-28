#!/usr/bin/env escript
%%! -noshell
%% Closing an ICE connection must not hold up the engine's other commands.
%% libjuice's juice_destroy joins the agent's server-name resolver; while the
%% network is gone that lookup takes seconds, and every command once waited
%% behind it (iPhone, 2026-11-30). A STUN host under .local stands in for the
%% missing network: macOS gives up on it only after about 5 s.
-mode(compile).

main(_) ->
    Root=filename:absname(filename:join([filename:dirname(escript:script_name()),"..","..",".."])),
    [code:add_patha(P) || P <- filelib:wildcard(filename:join(Root,"builds/intermediates/control/default/lib/*/ebin"))],
    Engine=ba_audio_engine:program(filename:join(Root,"builds")),
    case filelib:is_regular(Engine) of
        true -> ok;
        false -> io:format("UNAVAILABLE: build the engine (scripts/platforms/macOS/build-engine.sh, Windows: build-engine.py)~n"),halt(2)
    end,
    logger:set_primary_config(level,warning),
    process_flag(trap_exit,true),
    Clock=fun(Monotonic) -> Monotonic+erlang:time_offset(nanosecond) end,
    {ok,E}=ba_audio_engine:start_link(#{executable => Engine,clock => Clock}),
    {ok,_}=ba_audio_engine:command(E,#{op => connect,conn => 1,stun => [<<"nobody-answers-ba-test.local">>,3478]}),
    T0=erlang:monotonic_time(millisecond),
    {ok,_}=ba_audio_engine:command(E,#{op => disconnect,conn => 1}),
    {ok,_}=ba_audio_engine:command(E,#{op => status}),
    Took=erlang:monotonic_time(millisecond)-T0,
    case Took<500 of
        true -> io:format("PASS: disconnect and the next command answered in ~b ms~n",[Took]),halt(0);
        false -> io:format("FAIL: disconnect held the engine for ~b ms~n",[Took]),halt(1)
    end.
