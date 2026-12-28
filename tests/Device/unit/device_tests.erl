-module(device_tests).
-behaviour(device_api).
-export([commands/0,command/2]).
-include_lib("eunit/include/eunit.hrl").

commands() -> [{temperature,owner,read,<<"Temperature in Celsius.">>,
    [{<<"unit">>,{enum,[celsius]},optional,<<"Temperature unit.">>}]}].
command(temperature,#{<<"unit">> := Unit}) -> {ok,Unit=:=celsius};
command(temperature,_) -> {ok,4.2}.

components_test() ->
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        {ok,Raw}=swarm_device:start(#{name => <<"Network only">>}),
        ?assertEqual({error,unsupported},device:install(Raw,?MODULE)),
        ok=swarm_device:stop(Raw),
        Options=#{name => <<"Fridge">>,components => [?MODULE]},
        ?assertEqual({error,invalid_components},device:start(Options#{components := [?MODULE,?MODULE]})),
        {ok,A}=device:start(Options),
        {ok,B}=device:start(#{name => <<"Other">>}),
        ?assertEqual({error,requires_restart},device:install(B,device_sensor)),
        ?assertNot(maps:is_key(device_sensor,device:describe(B))),
        ?assertEqual(commands(),maps:get(?MODULE,device:describe(A))),
        ?assertNot(maps:is_key(?MODULE,device:describe(B))),
        ?assertMatch(#{<<"result">> := 4.2},device:invoke(A,?MODULE,temperature,#{<<"method">> => <<"snapshot">>})),
        ?assertMatch(#{<<"result">> := true},device:invoke(A,?MODULE,temperature,#{<<"unit">> => <<"celsius">>})),
        ?assertMatch(#{<<"error">> := <<"Expected unit",_/binary>>},
                     device:invoke(A,?MODULE,temperature,#{<<"unit">> => <<"unknown">>})),
        ?assertEqual({error,unsupported},device:invoke(B,?MODULE,temperature,#{})),
        ?assertEqual({error,unsupported},device:invoke(A,?MODULE,snapshot,#{})),
        ok=device:stop(B),
        ?assertMatch(#{<<"result">> := 4.2},device:invoke(A,?MODULE,temperature,#{})),
        ok=device:stop(A)
    after gen_server:stop(Host) end.

%% Both startup paths supervise the same provider. A late installation
%% must not change the neighbour's commands or restart either sensor.
lifecycle_test() ->
    Original=swarm_settings:component(device_apis),
    Runtime=swarm_settings:component(runtime_children),
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    os:unsetenv("BA_STATE_DIR"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$D)),
    ok=application:set_env(ba_device,runtime_children,#{}),
    ok=application:set_env(ba_device,device_apis,[device_sensor]),
    try
        {ok,Sup}=swarm_device_sup:start_link(),unlink(Sup),
        try
            %% The default Device also works alone before a host exists.
            ?assertMatch(#{<<"result">> := true},device:invoke(default,device_sensor,sensor,#{})),
            {ok,Host}=swarm_devices:start_link(),unlink(Host),
            try compare_devices(Sup) after gen_server:stop(Host) end
        after gen_server:stop(Sup,shutdown,5000) end
    after
        application:set_env(ba_device,device_apis,Original),
        application:set_env(ba_device,runtime_children,Runtime),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env]
    end.

compare_devices(Sup) ->
    {ok,Shared}=device:start(#{name => <<"Sensor">>,components => [device_sensor]}),
    SharedSup=swarm_device:run(Shared,fun() -> swarm_device_scope:ref(swarm_device_sup) end),
    DefaultPid=sensor(Sup),SharedPid=sensor(SharedSup),
    ?assertNotEqual(DefaultPid,SharedPid),
    ok=device:install(default,?MODULE),
    ?assertEqual({error,unsupported},device:invoke(Shared,?MODULE,temperature,#{})),
    ok=device:install(Shared,?MODULE),
    [begin
         ok=device:install(D,?MODULE),
         ?assertMatch(#{<<"result">> := true},device:invoke(D,device_sensor,sensor,#{})),
         ?assertMatch(#{<<"result">> := 4.2},device:invoke(D,?MODULE,temperature,#{}))
     end || D <- [default,Shared]],
    ?assertEqual(DefaultPid,sensor(Sup)),
    ?assertEqual(SharedPid,sensor(SharedSup)),
    ok=supervisor:terminate_child(SharedSup,device_sensor),
    {ok,Replacement}=supervisor:restart_child(SharedSup,device_sensor),
    ?assertNot(is_process_alive(SharedPid)),
    ?assertMatch(#{<<"result">> := 4.2},device:invoke(Shared,?MODULE,temperature,#{})),
    ok=device:stop(Shared),
    ?assertNot(is_process_alive(Replacement)),
    ?assert(is_process_alive(DefaultPid)).

sensor(Sup) ->
    {device_sensor,Pid,_,_}=lists:keyfind(device_sensor,1,supervisor:which_children(Sup)),
    Pid.
