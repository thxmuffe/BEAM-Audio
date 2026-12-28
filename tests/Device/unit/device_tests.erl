-module(device_tests).
-behaviour(swarm_device_api).
-export([commands/0,command/2]).
-include_lib("eunit/include/eunit.hrl").

commands() -> [{temperature,owner,read,<<"Temperature in Celsius.">>,[]}].
command(temperature,_) -> {ok,4.2}.

components_test() ->
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        Options=#{name => <<"Fridge">>,components => [?MODULE]},
        ?assertEqual({error,invalid_components},device:start(Options#{components := [?MODULE,?MODULE]})),
        {ok,A}=device:start(Options),
        {ok,B}=device:start(#{name => <<"Other">>}),
        ?assertEqual(commands(),maps:get(?MODULE,device:describe(A))),
        ?assertNot(maps:is_key(?MODULE,device:describe(B))),
        ?assertMatch(#{<<"result">> := 4.2},device:invoke(A,?MODULE,temperature,#{<<"method">> => <<"snapshot">>})),
        ?assertEqual({error,unsupported},device:invoke(B,?MODULE,temperature,#{})),
        ?assertEqual({error,unsupported},device:invoke(A,?MODULE,snapshot,#{})),
        ok=device:stop(B),
        ?assertMatch(#{<<"result">> := 4.2},device:invoke(A,?MODULE,temperature,#{})),
        ok=device:stop(A)
    after gen_server:stop(Host) end.
