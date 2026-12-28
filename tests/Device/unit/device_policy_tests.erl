-module(device_policy_tests).
-export([resources/0]).
-include_lib("eunit/include/eunit.hrl").

%% The host has rights, but this invalid provider declares an empty enum.
resources() -> (device_consent:resources())#{rights := #{}}.

%% A silent Audio CLI Device still uses the audio policy. A plain Device
%% shares the wire vocabulary without acquiring audio resources or rights.
selection_test() ->
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        ?assertEqual({error,invalid_components},swarm_device:start(#{name => <<"Invalid">>},
            #{command_api => device_api,resource_policy => ?MODULE})),
        {ok,Plain}=device:start(#{name => <<"Plain">>}),
        {ok,Audio}=swarm_device:start(#{name => <<"Audio">>},ba_audio_api:silent_components()),
        ?assertEqual([<<"ban">>,<<"grant">>],choices(Plain,device_rights,grant_privilege,<<"privilege">>)),
        ?assertEqual([<<"ban">>,<<"grant">>,<<"on_air">>],choices(Audio,device_rights,grant_privilege,<<"privilege">>)),
        ?assertEqual([always,ask,no],choices(Plain,device_consent,policy,<<"value">>)),
        ?assertNot(lists:member(speaker,choices(Plain,device_consent,policy,<<"key">>))),
        ?assert(lists:member(speaker,choices(Audio,device_consent,policy,<<"key">>))),
        ?assertMatch(#{<<"error">> := <<"Expected privilege",_/binary>>},
                     device:invoke(Plain,device_rights,request_privilege,#{<<"privilege">> => <<"on_air">>})),
        ?assertMatch(#{<<"error">> := <<"Missing parameter value.">>},
                     device:invoke(Plain,device_consent,policy,#{<<"key">> => <<"inspect">>})),
        ?assertMatch(#{<<"error">> := <<"Expected value to be one of always, ask, no.">>},
                     device:invoke(Plain,device_consent,policy,#{<<"key">> => <<"inspect">>,<<"value">> => true})),
        swarm_device:run(Plain,fun() ->
            ?assertError({unknown_topic,<<"response_setting">>},swarm_gossip_owners:definition(<<"response_setting">>)),
            ?assertEqual([<<"ban">>,<<"grant">>],swarm_privileges:creator()),
            ?assert(swarm_privileges:valid([<<"on_air">>])),
            ?assertEqual({error,unsupported_right},device_rights:request(on_air)),
            ?assertNot(maps:is_key(speaker,maps:get(policies,swarm_device_config:snapshot()))),
            ?assertNot(device_consent:allowed(speaker))
        end),
        ?assertMatch(#{<<"error">> := null},device:invoke(Plain,device_consent,policy,
                     #{<<"key">> => <<"inspect">>,<<"value">> => <<"always">>})),
        swarm_device:run(Plain,fun() ->
            {ok,Token}=device_consent:enter(inspect),
            ?assert(device_consent:valid(inspect,Token)),
            %% This test is also the client changing consent. Finish the
            %% inspection first so the client does not wait on itself.
            ok=swarm_device_scope:leave(swarm_permission_pg,inspect),
            ok=device_consent:policy(inspect,no),
            ?assertNot(device_consent:valid(inspect,Token))
        end),
        ?assertMatch(#{<<"error">> := null},device:invoke(Audio,device_consent,policy,
                     #{<<"key">> => <<"calibration">>,<<"value">> => <<"no">>})),
        swarm_device:run(Audio,fun() ->
            ?assertEqual([<<"ban">>,<<"grant">>,<<"on_air">>],swarm_privileges:creator()),
            ?assertMatch(#{kind := response_setting},swarm_gossip_owners:definition(<<"response_setting">>)),
            ?assertMatch(#{kind := silence,lifetime := 10000},swarm_gossip_owners:definition(<<"silence:all">>)),
            ?assertEqual(skip,ba_audio_policy:calibration_role()),
            ?assertNot(ba_audio_policy:allowed(broadcast)),
            ?assertEqual(undefined,swarm_device_scope:where(ba_audio_device))
        end)
    after gen_server:stop(Host,shutdown,infinity) end.

choices(Device,Provider,Command,Key) ->
    {_,_,_,_,Params}=lists:keyfind(Command,1,maps:get(Provider,device:describe(Device))),
    {_,{enum,Values},_,_}=lists:keyfind(Key,1,Params),
    Values.
