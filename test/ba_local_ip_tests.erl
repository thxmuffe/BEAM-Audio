-module(ba_local_ip_tests).
-include_lib("eunit/include/eunit.hrl").

startup_address_test() ->
    Name="BA_LOCAL_IP",
    Previous=os:getenv(Name),
    Saved=application:get_env(ba_device,local_ip),
    try
        os:putenv(Name,"127.0.0.1"),
        ?assertEqual(ok,ba_local_ip:configure()),
        IP={127,0,0,1},
        ?assertEqual({ok,[{"configured",[{flags,[up,running]},{addr,IP}]}]},ba_local_ip:getifaddrs()),
        ?assertEqual([IP],ba_stream_route:interfaces()),
        ?assertEqual(<<"127.0.0.1">>,maps:get(bind_address,ba_stream_route:ice_config(<<"peer">>))),
        os:putenv(Name,"fd00::10"),
        ?assertEqual(ok,ba_local_ip:configure()),
        ?assertEqual(<<"fd00::10">>,maps:get(bind_address,ba_stream_route:ice_config(<<"peer">>))),
        lists:foreach(fun(Bad) ->
            os:putenv(Name,Bad),
            ?assertEqual({error,{invalid_local_ip,Name}},ba_local_ip:configure())
        end,["","localhost","0.0.0.0","::","127.0.0.1:5000"]),
        os:unsetenv(Name),
        ?assertEqual(ok,ba_local_ip:configure()),
        ?assertEqual(undefined,ba_local_ip:address()),
        ?assertNot(maps:is_key(bind_address,ba_stream_route:ice_config(<<"peer">>)))
    after
        case Previous of false -> os:unsetenv(Name); _ -> os:putenv(Name,Previous) end,
        case Saved of undefined -> application:unset_env(ba_device,local_ip);
            {ok,Address} -> application:set_env(ba_device,local_ip,Address) end
    end.
