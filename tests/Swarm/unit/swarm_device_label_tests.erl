-module(swarm_device_label_tests).
-include_lib("eunit/include/eunit.hrl").
labels_test() ->
    A=swarm_device_label:format(<<"MacBook Air">>,<<>>,<<"ABCDEF012345">>),
    ?assertEqual(<<"MacBook Air | ABCDEF01">>,A),
    ?assertNotEqual(A,swarm_device_label:format(<<"MacBook Air">>,<<>>,<<"12345678FFFF">>)),
    ?assertEqual(<<"AVOIN | Web | 64416 | ABCDEF01">>,
        swarm_device_label:format(<<"AVOIN">>,<<"http://127.0.0.1:64416">>,<<"ABCDEF012345">>)),
    ?assertEqual(<<"Paavo’s iPhone (2) | ABCDEF01"/utf8>>,
        swarm_device_label:format(<<"Paavo’s iPhone (2)"/utf8>>,<<>>,<<"ABCDEF012345">>)),
    Long=swarm_device_label:format(unicode:characters_to_binary(lists:duplicate(100,16#1F600)),
        <<"http://127.0.0.1:65535">>,<<"ABCDEF012345">>),
    ?assert(byte_size(Long)=<256),?assert(is_list(unicode:characters_to_list(Long))).

platform_labels_test() ->
    Old=os:getenv("BA_PLATFORM"),
    try
        os:putenv("BA_PLATFORM","mac"),
        ?assertEqual(<<"Mac | BC-CG69">>,swarm_device_label:display(<<"BC-CG69">>)),
        os:putenv("BA_PLATFORM","ios"),
        ?assertEqual(<<"iPhone | Paavo’s iPhone"/utf8>>,swarm_device_label:display(<<"Paavo’s iPhone"/utf8>>))
    after case Old of false -> os:unsetenv("BA_PLATFORM");_ -> os:putenv("BA_PLATFORM",Old) end end.

ios_device_name_test() ->
    Old=[{K,os:getenv(K)} || K <- ["BA_PLATFORM","BA_DEVICE_NAME"]],
    try
        os:putenv("BA_PLATFORM","ios"),os:putenv("BA_DEVICE_NAME","Paavo's iPhone"),
        ?assertEqual("Paavo's iPhone",swarm_device_label:os_name()),
        ?assertEqual(<<"iPhone | Paavo's iPhone | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>)),
        os:unsetenv("BA_DEVICE_NAME"),?assertEqual("iPhone",swarm_device_label:os_name())
    after lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old) end.

android_device_name_test() ->
    Old=[{K,os:getenv(K)} || K <- ["BA_PLATFORM","BA_DEVICE_NAME"]],
    try
        os:putenv("BA_PLATFORM","android"),os:putenv("BA_DEVICE_NAME","Pixel 9"),
        ?assertEqual(<<"Android | Pixel 9 | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>)),
        os:unsetenv("BA_DEVICE_NAME"),?assertEqual("Android",swarm_device_label:os_name())
    after lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old) end.

native_app_hosting_device_web_is_not_web_test() ->
    Old=[{K,os:getenv(K)} || K <- ["BA_PLATFORM","BA_DEVICE_NAME","BA_NATIVE_APP"]],
    Origin=persistent_term:get({ba_device_web,origin},undefined),
    try
        os:putenv("BA_PLATFORM","windows"),os:putenv("BA_DEVICE_NAME","PC"),
        persistent_term:put({ba_device_web,origin},<<"http://127.0.0.1:57528">>),
        Type=swarm_device_label:display(<<"PC">>),
        ?assertEqual(<<Type/binary," | Web | 57528 | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>)),
        os:putenv("BA_NATIVE_APP","1"),
        ?assertEqual(<<Type/binary," | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>))
    after
        lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old),
        case Origin of undefined -> persistent_term:erase({ba_device_web,origin});V -> persistent_term:put({ba_device_web,origin},V) end
    end.

observer_label_is_visible_before_the_host_name_test() ->
    Old=[{K,os:getenv(K)} || K <- ["BA_PLATFORM","BA_DEVICE_NAME"]],
    Observer=application:get_env(ba_device,session_observer),
    try
        os:putenv("BA_PLATFORM","mac"),os:putenv("BA_DEVICE_NAME","Test Mac"),
        application:set_env(ba_device,session_observer,true),
        ?assertEqual(<<"CLI Mac | Test Mac | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>)),
        application:set_env(ba_device,session_observer,false),
        ?assertEqual(<<"Mac | Test Mac | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>))
    after
        lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old),
        case Observer of undefined -> application:unset_env(ba_device,session_observer);{ok,V} -> application:set_env(ba_device,session_observer,V) end
    end.

given_name_is_quoted_test() ->
    Old=[{K,os:getenv(K)} || K <- ["BA_PLATFORM","BA_DEVICE_NAME","BA_DEVICE_GIVEN_NAME"]],
    try
        os:putenv("BA_PLATFORM","mac"),os:putenv("BA_DEVICE_NAME","Test Mac"),
        os:putenv("BA_DEVICE_GIVEN_NAME"," Azure-1 "),
        ?assertEqual(<<"Mac | “Azure-1” | ABCDEF01"/utf8>>,swarm_device_label:local(<<"ABCDEF012345">>)),
        os:putenv("BA_DEVICE_GIVEN_NAME","Left | Right"),
        ?assertEqual(<<"Mac | “Left / Right” | ABCDEF01"/utf8>>,swarm_device_label:local(<<"ABCDEF012345">>)),
        os:putenv("BA_DEVICE_GIVEN_NAME",""),
        ?assertEqual(<<"Mac | Test Mac | ABCDEF01">>,swarm_device_label:local(<<"ABCDEF012345">>))
    after lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old) end.

windows_family_type_test() ->
    Reg=fun(V) -> "\r\nHKEY_LOCAL_MACHINE\\HARDWARE\\DESCRIPTION\\System\\BIOS\r\n    SystemFamily    REG_SZ    "++V++"\r\n\r\n" end,
    ?assertEqual(<<"ThinkPad">>,swarm_device_label:family_type(Reg("ThinkPad E14 Gen 3"))),
    ?assertEqual(<<"Latitude">>,swarm_device_label:family_type(Reg("Latitude"))),
    ?assertEqual(<<"Windows">>,swarm_device_label:family_type(Reg("To be filled by O.E.M."))),
    ?assertEqual(<<"Windows">>,swarm_device_label:family_type(Reg("Default string"))),
    ?assertEqual(<<"Windows">>,swarm_device_label:family_type("ERROR: The system was unable to find the specified registry key or value.")).

%% The same cases as the web UI's plainName (src/Apps/webapp/test/store.test.mjs).
human_test() ->
    [?assertEqual(Shown,unicode:characters_to_binary(element(1,swarm_device_label:human(unicode:characters_to_binary(Label)))))
     || {Label,Shown} <- [{"Linux | “Azure-1” | 17A924C7",<<"Azure-1 Linux"/utf8>>},
         {"Mac | “Kitchen” | Web | 65013 | A149E45C",<<"Kitchen Mac Web"/utf8>>},
         {"Mac | BC-CG69GYK56R | 207A0678",<<"Mac"/utf8>>},
         {"iPhone | A9A23750",<<"iPhone"/utf8>>},
         {"iPhone | iPhone 12 mini | F2447ECC",<<"iPhone 12 mini"/utf8>>},
         {"iPhone | iPhoneX | F2447ECC",<<"iPhone"/utf8>>},
         {"Android | Pixel 9 | F2447ECC",<<"Pixel 9"/utf8>>},
         {"Android | “Kitchen” | F2447ECC",<<"Kitchen Android"/utf8>>}]].
