-module(swarm_device_tests).
-export([offline/1]).
-include_lib("eunit/include/eunit.hrl").

devices_test() ->
    Root=filename:join(os:getenv("TMPDIR",os:getenv("TEMP","/tmp")),"swarm-"++binary_to_list(swarm_hex:random(8))),
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED","BA_DEVICE_NAME"]],
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        Options=#{name => <<"A">>,root => Root},
        {ok,A}=swarm_device:start(Options),
        {ok,B}=swarm_device:start(Options#{name := <<"B">>}),
        ?assertMatch({error,{already_started,_}},swarm_device:start(Options)),
        ?assertMatch(#{<<"request_id">> := <<"r1">>,<<"error">> := null,<<"result">> := #{endpoint := true}},
                     swarm_device:request(A,#{<<"method">> => <<"readiness">>,<<"request_id">> => <<"r1">>})),
        ?assertMatch(#{<<"error">> := <<"Unsupported request.">>},
                     swarm_device:request(A,#{<<"method">> => <<"unknown_action">>})),
        Id=swarm_device:id(A),Other=swarm_device:id(B),
        ?assertNotEqual(Id,Other),
        ?assertEqual(default,swarm_device:current()),
        swarm_device:run(A,fun() ->
            ?assertEqual("A",swarm_settings:env("BA_DEVICE_NAME")),
            ok=swarm_settings:put(marker,first),
            ok=swarm_device_config:change(#{inspect => true},#{}),
            {ok,Token}=swarm_device_permission:enter(inspect),
            ok=swarm_published_state:open(test_key),
            ok=swarm_published_state:publish(test_key,first),
            _=swarm_published_state:subscribe(test_key),
            swarm_device:run(B,fun() ->
                ?assertEqual(unknown,swarm_published_state:read(test_key)),
                ?assertEqual(missing,swarm_settings:get(marker,missing)),
                ?assertNot(swarm_device_config:allowed(inspect)),
                ok=swarm_device_config:change(#{inspect => true},#{}),
                ?assertNot(swarm_device_permission:valid(inspect,Token)),
                ok=swarm_device_config:change(#{inspect => false},#{}),
                swarm_published_state:notify_all(test_key),
                swarm_published_state:notify(test_key),
                ?assertNot(swarm_measurements:enabled())
            end),
            receive {published_state,_,test_key,_} -> error(cross_device) after 0 -> ok end,
            ?assert(swarm_device_permission:valid(inspect,Token)),
            swarm_published_state:notify_all(test_key),
            receive {published_state,_,test_key,_} -> ok after 100 -> error(no_notice) end,
            swarm_published_state:unsubscribe(test_key),
            Parent=self(),
            swarm_session_scope:spawn(fun() -> Parent ! {child,swarm_authentication:device_id()} end),
            receive {child,Id} -> ok after 500 -> error(wrong_identity) end
        end),
        %% A restarted worker must rebind inside the same Device.
        Graph=fun() -> swarm_device_scope:where(swarm_local_graph) end,
        OtherGraph=swarm_device:run(B,Graph),
        swarm_device:run(A,fun() ->
            Sup=swarm_device_scope:ref(swarm_device_sup),
            Old=Graph(),
            swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
            ok=supervisor:terminate_child(Sup,swarm_local_graph),
            {ok,New}=supervisor:restart_child(Sup,swarm_local_graph),
            ?assertNotEqual(Old,New),
            ?assertEqual(New,Graph()),
            ?assertEqual(unknown,swarm_published_state:read(test_key))
        end),
        ?assertEqual(OtherGraph,swarm_device:run(B,Graph)),
        ok=swarm_device:stop(A),
        ?assertError(device_stopped,swarm_device:id(A)),
        {ok,Restored}=swarm_device:start(Options),
        ?assertEqual(Id,swarm_device:id(Restored)),
        ?assertEqual(first,swarm_device:run(Restored,fun() -> swarm_settings:get(marker,missing) end)),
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
            ?assertEqual(false,swarm_settings:env("BA_STATE_DIR")),
            ?assertMatch(#{<<"error">> := null},swarm_sessions:request(#{<<"method">> => <<"snapshot">>})),
            ok=swarm_settings:put(marker,true),
            ok=swarm_settings:flush()
        end),
        Id=swarm_device:id(D),
        ok=swarm_device:stop(D),
        {ok,Next}=swarm_device:start(#{name => <<"volatile">>}),
        ?assertNotEqual(Id,swarm_device:id(Next)),
        ?assertEqual(false,swarm_device:run(Next,fun() -> swarm_settings:get(marker,false) end))
    after gen_server:stop(Host,shutdown,infinity) end.

shared_session_test() ->
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        {ok,A}=swarm_device:start(#{name => <<"A">>}),
        {ok,B}=swarm_device:start(#{name => <<"B">>}),
        Id=swarm_hex:random(16),URL = <<"ws://127.0.0.1:12345/reception">>,
        {JoinA,ConnA}=open_scope(A,Id,URL),
        {JoinB,ConnB}=open_scope(B,Id,URL),
        ?assertNotEqual(JoinA,JoinB),
        ?assertNotEqual(ConnA,ConnB),
        swarm_device:run(A,fun() ->
            swarm_sessions:remember_peer(Id,peer),
            swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
            ?assertEqual([peer],swarm_sessions:connected_peers(Id)),
            swarm_reception_sup:relay_needed(peer),
            ?assertEqual([#{username => <<"A">>}],swarm_reception_sup:turn_servers(peer))
        end),
        ok=swarm_device:stop(A),
        ?assertNot(is_process_alive(JoinA)),
        ?assertNot(is_process_alive(ConnA)),
        swarm_device:run(B,fun() ->
            ?assertEqual([],swarm_sessions:connected_peers(Id)),
            ?assertEqual([],swarm_reception_sup:turn_servers(peer)),
            swarm_reception_sup:relay_needed(peer),
            ?assertEqual([#{username => <<"B">>}],swarm_reception_sup:turn_servers(peer)),
            ?assertEqual(#{URL => ConnB},swarm_reception_sup:connections()),
            ?assertEqual(JoinB,swarm_session_scope:run(Id,fun() -> swarm_session_scope:whereis(swarm_join) end))
        end)
    after gen_server:stop(Host,shutdown,infinity) end.

open_scope(Device,Id,URL) ->
    Expected=swarm_device:id(Device),
    ?assertMatch(#{device := Expected,<<"error">> := null},
                 swarm_device:request(Device,#{<<"method">> => <<"snapshot">>})),
    swarm_device:run(Device,fun() ->
        Trees=swarm_device_scope:where(swarm_session_trees_sup),
        {ok,_}=supervisor:start_child(Trees,#{id => {session,Id},type => supervisor,
            shutdown => infinity,start => {swarm_session_sup,start_link,[Id]}}),
        Join=swarm_session_scope:run(Id,fun() -> swarm_session_scope:whereis(swarm_join) end),
        ?assert(is_pid(Join)),
        ok=swarm_settings:put(runtime,#{reception_resolver => {?MODULE,offline},direct_stun_urls => []}),
        Owner=swarm_session_scope:run(Id,fun() -> swarm_session_scope:whereis(swarm_reception) end),
        Conn=swarm_reception_sup:ensure(URL,#{owner => Owner,url => URL}),
        ?assertMatch(#{id := Expected},gen_server:call(Conn,status)),
        swarm_reception_sup:turn(URL,[#{username => list_to_binary(swarm_settings:env("BA_DEVICE_NAME")),
                                      expires => erlang:system_time(second)+60}]),
        {Join,Conn}
    end).

offline(_) -> {error,offline}.

%% A supervisor which never asks for its Device must not cut its children off.
device_is_inherited_past_an_unaware_parent_test() ->
    Test=self(),Device={device,Test,none},
    spawn(fun() ->
        put(swarm_device_scope,Device),
        proc_lib:spawn_link(fun() ->
            proc_lib:spawn_link(fun() -> Test ! {inherited,swarm_device_scope:current()} end),
            receive after 100 -> ok end
        end),
        receive after 100 -> ok end
    end),
    ?assertEqual(Device,receive {inherited,D} -> D after 1000 -> none end).
