-module(swarm_clock_tests).
-include_lib("eunit/include/eunit.hrl").

%% The system clock makes the clock usable at once; Session time is UTC.
system_reference_test() ->
    with_clock(#{clock_reference => system},fun() ->
        #{state := synchronized,timeline := <<"utc">>,source := system,utc_time_ns := UTC}=swarm_clock:status(),
        ?assert(abs(UTC-erlang:system_time(nanosecond))<50000000),
        ?assertEqual(<<"utc">>,swarm_clock:id())
    end).

%% An unreachable time server leaves the system reading in place and says why.
unreachable_server_keeps_system_time_test() ->
    with_clock(#{clock_reference => {ntp,"127.0.0.1",9},clock_interval_ms => 100},fun() ->
        await(fun() -> maps:get(last_error,swarm_clock:status())=/=null end),
        ?assertMatch(#{state := synchronized,source := system},swarm_clock:status())
    end).

resync_replaces_the_pending_read_timer_test() ->
    with_clock(#{clock_reference => {ntp,"127.0.0.1",9},clock_interval_ms => 60000},fun() ->
        Pid=whereis(swarm_clock),
        {ok,Old}=read_timer(Pid),
        [swarm_clock:resync(network_changed) || _ <- lists:seq(1,3)],
        #{timer := undefined,query := {Worker,Monitor}}=sys:get_state(Pid),
        ?assertEqual(false,erlang:read_timer(Old)),
        Pid ! {timeout,Old,read},
        ?assertMatch(#{timer := undefined,query := {Worker,Monitor}},sys:get_state(Pid)),
        {ok,New}=read_timer(Pid),
        ?assertNotEqual(Old,New),
        Pid ! {timeout,Old,read},
        ?assertMatch(#{timer := New,query := undefined},sys:get_state(Pid))
    end).

%% Waking: the wall clock moved on without Erlang's. The clock is read at once,
%% and a query from before the sleep cannot bring the old time back.
wake_reads_the_clock_again_test() ->
    with_clock(#{clock_reference => {ntp,"127.0.0.1",9},clock_interval_ms => 60000},fun() ->
        Pid=whereis(swarm_clock),
        {ok,_}=read_timer(Pid),
        Slept=676*1000000000,
        sys:replace_state(Pid,fun(#{os_offset := O,clock := #{mapping := M}=C}=S) ->
            At=erlang:monotonic_time(nanosecond),
            Old=swarm_clock_mapping:new(At,swarm_clock_mapping:offset(M,At)-Slept),
            S#{os_offset := O-Slept,clock := C#{mapping := Old},query := undefined}
        end),
        Pid ! wake_check,
        #{query := {Query,_},os_offset := Now}=sys:get_state(Pid),
        #{utc_time_ns := UTC}=swarm_clock:status(),
        ?assert(abs(UTC-os:system_time(nanosecond))<50000000),
        %% No further sleep: nothing is read again.
        Pid ! wake_check,
        #{query := Same,os_offset := Later}=sys:get_state(Pid),
        ?assert(Same=:=undefined orelse element(1,Same)=:=Query),
        ?assert(abs(Later-Now)<250000000),
        %% Asleep again with a query under way: that query is dropped.
        sys:replace_state(Pid,fun(#{os_offset := O}=S) ->
            Stale=spawn(fun() -> receive after infinity -> ok end end),
            put(stale,Stale),
            S#{os_offset := O-Slept,query := {Stale,monitor(process,Stale)}}
        end),
        {dictionary,Dict}=process_info(Pid,dictionary),Stale=proplists:get_value(stale,Dict),
        Pid ! wake_check,
        #{query := {Fresh,_}}=sys:get_state(Pid),
        ?assertNotEqual(Stale,Fresh),?assertNot(is_process_alive(Stale))
    end).

read_timer(Pid) ->
    await(fun() -> is_reference(maps:get(timer,sys:get_state(Pid))) end),
    {ok,maps:get(timer,sys:get_state(Pid))}.

with_clock(Env,Fun) ->
    application:load(ba_device),
    Keys=maps:keys(Env),
    [application:set_env(ba_device,K,V) || {K,V} <- maps:to_list(Env)],
    {ok,Graph}=swarm_local_graph:start_link(),
    {ok,Pid}=swarm_clock:start_link(),
    try Fun() after unlink(Pid),gen_server:stop(Pid),gen_server:stop(Graph),[application:unset_env(ba_device,K) || K <- Keys] end.

await(F) -> await(F,100).
await(F,0) -> ?assert(F());
await(F,N) -> case F() of true -> ok;false -> timer:sleep(20),await(F,N-1) end.
