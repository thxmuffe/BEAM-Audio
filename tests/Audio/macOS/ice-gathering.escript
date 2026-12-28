#!/usr/bin/env escript
%%! -noshell
%% Unresponsive STUN must not delay a usable host-candidate connection.
-mode(compile).

main(_) ->
    Root=filename:absname(filename:join([filename:dirname(escript:script_name()),"..","..",".."])),
    [code:add_patha(P) || P <- filelib:wildcard(filename:join(Root,"builds/intermediates/control/default/lib/*/ebin"))],
    process_flag(trap_exit,true),logger:set_primary_config(level,warning),
    {ok,Sink}=gen_udp:open(0,[binary,{ip,{127,0,0,1}},{active,false}]),
    {ok,Port}=inet:port(Sink),
    Program=ba_audio_engine:program(filename:join(Root,"builds")),
    Clock=fun(Mono) -> Mono+erlang:time_offset(nanosecond) end,
    Start=fun() -> {ok,E}=ba_audio_engine:start_link(#{executable => Program,clock => Clock}),E end,
    A=Start(),B=Start(),
    Config=#{op => connect,conn => 1,bind_address => <<"127.0.0.1">>,stun => [<<"127.0.0.1">>,Port]},
    try
        Began=erlang:monotonic_time(millisecond),
        {ok,_}=ba_audio_engine:command(A,Config),
        {ok,_}=ba_audio_engine:command(B,Config),
        DA=description(A),DB=description(B),
        true=binary:match(DA,<<"a=end-of-candidates">>)=:=nomatch,
        true=binary:match(DB,<<"a=end-of-candidates">>)=:=nomatch,
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => DB}),
        {ok,_}=ba_audio_engine:command(B,#{op => remote,conn => 1,description => DA}),
        connected(A),connected(B),
        %% An identical partial description must remain idempotent.
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => DB}),
        %% Later candidates and completion update that same connection.
        More= <<DB/binary,"a=candidate:9999 1 UDP 1 127.0.0.1 9 typ host\r\n">>,
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => More}),
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => More}),
        %% Compact signalling can renumber a candidate after sorting.
        Renumbered=binary:replace(More,<<"a=candidate:9999 ">>,<<"a=candidate:9998 ">>),
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => Renumbered}),
        Complete= <<More/binary,"a=end-of-candidates\r\n">>,
        {ok,_}=ba_audio_engine:command(A,#{op => remote,conn => 1,description => Complete}),
        Took=erlang:monotonic_time(millisecond)-Began,
        true=Took<2000,
        io:format("PASS: native ICE connected in ~B ms while STUN gathering was incomplete~n",[Took])
    after
        [try gen_server:stop(E) catch exit:_ -> ok end || E <- [A,B]],gen_udp:close(Sink)
    end.

description(Engine) ->
    receive {ba_audio_engine,Engine,#{event := <<"ice_description">>,description := D}} -> D
    after 1500 -> error(description_waited_for_stun) end.
connected(Engine) ->
    receive
        {ba_audio_engine,Engine,#{event := <<"ice_state">>,state := State}} when State=:= <<"connected">>;State=:= <<"completed">> -> ok;
        {ba_audio_engine,Engine,_} -> connected(Engine)
    after 1500 -> error(ice_did_not_connect) end.
