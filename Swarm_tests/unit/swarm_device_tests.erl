-module(swarm_device_tests).
-include_lib("eunit/include/eunit.hrl").

devices_test() ->
    Root=filename:join(os:getenv("TMPDIR",os:getenv("TEMP","/tmp")),"swarm-"++binary_to_list(ba_hex:random(8))),
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED","BA_DEVICE_NAME"]],
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        Options=#{name => <<"A">>,root => Root},
        {ok,A}=swarm_device:start(Options),
        {ok,B}=swarm_device:start(Options#{name := <<"B">>}),
        ?assertMatch({error,{already_started,_}},swarm_device:start(Options)),
        Id=swarm_device:id(A),Other=swarm_device:id(B),
        ?assertNotEqual(Id,Other),
        ?assertEqual(default,swarm_device:current()),
        swarm_device:run(A,fun() ->
            ?assertEqual("A",ba_settings:env("BA_DEVICE_NAME")),
            ok=ba_settings:put(marker,first),
            ok=ba_device_config:change(#{speaker => true},#{}),
            {ok,Token}=ba_device_permission:enter(playback),
            ok=ba_published_state:open(test_key),
            ok=ba_published_state:publish(test_key,first),
            _=ba_published_state:subscribe(test_key),
            swarm_device:run(B,fun() ->
                ?assertEqual(unknown,ba_published_state:read(test_key)),
                ?assertEqual(missing,ba_settings:get(marker,missing)),
                ?assertNot(ba_device_permission:allowed(playback)),
                ok=ba_device_config:change(#{speaker => true},#{}),
                ?assertNot(ba_device_permission:valid(playback,Token)),
                ok=ba_device_config:change(#{speaker => false},#{}),
                ba_published_state:notify_all(test_key),
                ba_published_state:notify(test_key),
                ?assertNot(swarm_measurements:enabled())
            end),
            receive {published_state,_,test_key,_} -> error(cross_device) after 0 -> ok end,
            ?assert(ba_device_permission:valid(playback,Token)),
            ba_published_state:notify_all(test_key),
            receive {published_state,_,test_key,_} -> ok after 100 -> error(no_notice) end,
            ba_published_state:unsubscribe(test_key),
            Parent=self(),
            ba_session_scope:spawn(fun() -> Parent ! {child,ba_authentication:device_id()} end),
            receive {child,Id} -> ok after 500 -> error(wrong_identity) end
        end),
        %% A restarted worker must rebind inside the same Device.
        Graph=fun() -> swarm_device_scope:where(ba_local_graph) end,
        OtherGraph=swarm_device:run(B,Graph),
        swarm_device:run(A,fun() ->
            Sup=swarm_device_scope:ref(ba_device_sup),
            Old=Graph(),
            ok=supervisor:terminate_child(Sup,ba_local_graph),
            {ok,New}=supervisor:restart_child(Sup,ba_local_graph),
            ?assertNotEqual(Old,New),
            ?assertEqual(New,Graph()),
            ?assertEqual(unknown,ba_published_state:read(test_key))
        end),
        ?assertEqual(OtherGraph,swarm_device:run(B,Graph)),
        ok=swarm_device:stop(A),
        ?assertError(device_stopped,swarm_device:id(A)),
        {ok,Restored}=swarm_device:start(Options),
        ?assertEqual(Id,swarm_device:id(Restored)),
        ?assertEqual(first,swarm_device:run(Restored,fun() -> ba_settings:get(marker,missing) end)),
        ?assertEqual(Other,swarm_device:id(B)),
        ?assertEqual(Env,[{K,os:getenv(K)} || {K,_} <- Env])
    after
        gen_server:stop(Host,shutdown,infinity),
        file:del_dir_r(Root)
    end.

ephemeral_test() ->
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        {ok,D}=swarm_device:start(#{name => <<"volatile">>}),
        swarm_device:run(D,fun() ->
            ?assertEqual(false,ba_settings:env("BA_STATE_DIR")),
            ?assertMatch(#{<<"error">> := _},ba_sessions:request(#{<<"method">> => <<"snapshot">>})),
            ok=ba_settings:put(marker,true),
            ok=ba_settings:flush()
        end),
        Id=swarm_device:id(D),
        ok=swarm_device:stop(D),
        {ok,Next}=swarm_device:start(#{name => <<"volatile">>}),
        ?assertNotEqual(Id,swarm_device:id(Next)),
        ?assertEqual(false,swarm_device:run(Next,fun() -> ba_settings:get(marker,false) end))
    after gen_server:stop(Host,shutdown,infinity) end.
