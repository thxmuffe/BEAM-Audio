-module(swarm_published_state_tests).
-include_lib("eunit/include/eunit.hrl").

subscription_notifies_only_on_value_change_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),
    unlink(PubSub),
    {ok,Graph}=swarm_local_graph:start_link(),
    Key=ba_test_published_value,
    _=swarm_published_state:open(Key),
    try
        ?assertEqual(unknown,swarm_published_state:subscribe(Key)),
        ok=swarm_published_state:publish(Key,#{value => ready,age => 2},ready),
        Revision=receive {published_state,undefined,Key,Rev} -> Rev after 1000 -> error(no_publication) end,
        ok=swarm_published_state:publish(Key,#{value => ready,age => 3},ready),
        ?assertMatch({ok,#{revision := Revision,value := #{age := 3}}},swarm_published_state:read(Key)),
        receive {published_state,undefined,Key,_} -> error(unchanged_publication) after 0 -> ok end,
        ok=swarm_published_state:publish(Key,running),
        receive {published_state,undefined,Key,New} when New>Revision -> ok after 1000 -> error(no_update) end,
        ok=swarm_published_state:unsubscribe(Key),
        ok=swarm_published_state:publish(Key,stopped),
        receive {published_state,undefined,Key,_} -> error(unsubscribed_update) after 0 -> ok end
    after
        gen_server:stop(Graph),
        gen_server:stop(PubSub)
    end.

read_returns_while_owner_has_unhandled_refresh_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    Parent=self(),Key=ba_test_slow_publisher,
    {Pid,Ref}=spawn_monitor(fun() ->
        _=swarm_published_state:open(Key),
        ok=swarm_published_state:publish(Key,ready),
        Parent ! published,
        receive stop -> ok end
    end),
    try
        receive published -> ok after 1000 -> error(no_initial_value) end,
        ?assertMatch({ok,#{value := ready}},swarm_published_state:read(Key,Pid)),
        ?assertMatch({messages,[{'$gen_cast',{refresh_published_state,Key}}]},process_info(Pid,messages))
    after
        Pid ! stop,
        receive {'DOWN',Ref,process,Pid,normal} -> ok after 1000 -> error(owner_did_not_stop) end
    end,
    ?assertEqual(unknown,swarm_published_state:read(Key)),
    gen_server:stop(Graph).

audio_snapshot_is_readable_while_transport_diagnostics_wait_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    Parent=self(),Key=ba_stream_host_state,
    _=swarm_published_state:open(Key),
    Worker=spawn(fun() ->
        receive {'$gen_call',From,status} ->
            Parent ! transport_requested,
            receive release -> gen_server:reply(From,#{connected => true}) end
        end
    end),
    View=#{subscriptions => #{sub => #{state => active}},provider_status => []},
    try
        ok=swarm_published_state:publish(Key,#{view => View,workers => #{{subscription,sub} => Worker}}),
        spawn(fun() -> Parent ! {detailed,ba_stream_host:diagnostic_snapshot()} end),
        receive transport_requested -> ok after 1000 -> error(no_transport_request) end,
        ?assertEqual(View,ba_stream_host:published_snapshot()),
        Worker ! release,
        receive {detailed,Detailed} ->
            ?assertMatch(#{subscriptions := #{sub := #{transport := #{connected := true}}}},Detailed)
        after 1000 -> error(no_transport_status) end
    after
        exit(Worker,kill),gen_server:stop(Graph)
    end.

audio_refresh_coalesces_and_ignores_reply_after_timeout_test() ->
    Parent=self(),
    Engine=spawn(fun Loop() ->
        receive
            {'$gen_call',From,{command,#{op := levels}}} -> Parent ! {meter_request,From},Loop();
            {reply,From,Value} -> gen_server:reply(From,Value),Loop();
            stop -> ok
        end
    end),
    true=register(ba_audio_engine,Engine),
    try
        Refresh={refresh_published_state,ba_audio_handler_state},
        Idle=#{history => ba_level_history:new()},
        {noreply,Waiting}=ba_audio_observer:handle_cast(Refresh,Idle),
        {noreply,Waiting}=ba_audio_observer:handle_cast(Refresh,Waiting),
        First=receive {meter_request,From} -> From after 1000 -> error(no_meter_request) end,
        receive {meter_request,_} -> error(duplicate_meter_request) after 0 -> ok end,
        #{level_request := {_,Timer,_}}=Waiting,
        erlang:cancel_timer(Timer),
        {noreply,Cleared}=ba_audio_observer:handle_info({timeout,Timer,levels},Waiting),
        ?assertEqual(Idle,Cleared),
        Engine ! {reply,First,{ok,#{}}},
        {noreply,WaitingAgain}=ba_audio_observer:handle_cast(Refresh,Cleared),
        Second=receive {meter_request,From2} -> From2 after 1000 -> error(no_refresh) end,
        Engine ! {reply,Second,{ok,#{speaker => #{peak_db => -12}}}},
        receive {_,{ok,#{speaker := #{peak_db := -12}}}}=Reply ->
            ?assertMatch({noreply,#{level_snapshot := {_,#{speaker := #{peak_db := -12}},_}}},
                         ba_audio_observer:handle_info(Reply,WaitingAgain))
        after 1000 -> error(no_meter_reply)
        end
    after
        unregister(ba_audio_engine),Engine ! stop
    end.
