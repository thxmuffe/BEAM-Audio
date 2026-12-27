-module(ba_cli_tests).
-include_lib("eunit/include/eunit.hrl").
-export([idle_link/0,close/1]).
close(_) -> ok.
idle_link() -> {ok,spawn_link(fun Loop() -> receive stop -> ok;_ -> Loop() end end)}.

command_parser_and_no_restore_command_test() ->
    Spec=ba_cli:spec("/tmp"),
    [?assertMatch({ok,_,_,#{handler := _}},argparse:parse(Args,Spec,#{progname => "beamaudio"}))
        || Args <- [["kill"],["kill","--all"],["kill","--devicename","one"],
                    ["kill","device"],["kill","device","--all"],["list"]]],
    ?assertMatch({ok,#{yes := true,all := true},_,_},
        argparse:parse(["stop","device","--all","--yes"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{yes := false},_,_},
        argparse:parse(["stop","device","--all"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{state := true,deviceid := "1234"},_,_},
        argparse:parse(["inspect","device","--deviceid","1234","--state"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{tail := 32000},_,_},
        argparse:parse(["inspect","logs","--deviceid","1234","--output","/tmp/log","--tail","32000"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({error,_},argparse:parse(["inspect","logs","--output","/tmp/log","--tail","0"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{enable := "speaker"},_,_},argparse:parse(["new","device","--devicename","one","--createsession","--enable","speaker"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({error,_},argparse:parse(["start","device","--devicename","one"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{deviceid := "1298214989847"},["beamaudio","inspect"],_},
        argparse:parse(["inspect","--deviceid","1298214989847"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{web_assets := "/tmp",web_port := 0},_,_},
        argparse:parse(["new","device","--devicename","one","--web-assets","/tmp","--web-port","0"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{devicename := "one",all := true},_,_},
        argparse:parse(["monitor","--all","--devicename","one"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{no_user_state := true,all := true},_,_},
        argparse:parse(["monitor","--all","--no-user-state"],Spec,#{progname => "beamaudio"})),
    ?assertNot(ba_cli_store:valid_name("../other")),?assert(ba_cli_store:valid_name("test-1")).

bare_command_targets_test() ->
    Home=filename:join("/tmp","ba-cli-defaults-"++integer_to_list(erlang:unique_integer([positive]))),
    Old=os:getenv("BA_CLI_HOME"),os:putenv("BA_CLI_HOME",Home),
    try
        ?assertEqual([],ba_cli:kill_names(#{})),
        ?assertEqual(none,ba_cli:list_origin(#{})),
        {ok,"one",_}=ba_cli_store:reserve("one",false,#{}),
        {ok,"two",_}=ba_cli_store:reserve("two",false,#{}),
        ?assertEqual(["one","two"],ba_cli:kill_names(#{})),
        ?assertEqual(["one"],ba_cli:kill_names(#{devicename => "one"})),
        ?assertEqual(["one","two"],ba_cli:kill_names(#{devicename => "one",all => true})),
        %% Stale records must not prevent a bare list, nor create a new Device.
        ?assertEqual(none,ba_cli:list_origin(#{})),
        ?assertEqual("one",ba_cli:list_origin(#{devicename => "one"})),
        ?assertEqual(["one","two"],ba_cli_store:names())
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(Home)
    end.

readiness_needs_real_work_and_fresh_progress_test() ->
    Base=#{session => #{state => authorized},consent => #{speaker => true,microphone => false,broadcast => true},
        clock => #{state => synchronized,offset_policy => #{ready => true}},
        handler => #{audio => #{broadcast => #{state => starting}}},audio => #{}},
    ?assertNot(maps:get(ready,swarm_device_api:readiness(Base))),
    Active=Base#{handler := #{audio => #{broadcast => #{state => running,blocks => 4}}},
        audio := #{subscriptions => #{one => #{state => active,playing => true,mix_ready => true,
            transport => #{stats => #{packets => 8}}}}}},
    ?assert(maps:get(ready,swarm_device_api:readiness(Active))),
    ?assert(maps:get('audio-flowing',swarm_device_api:readiness(Active,#{<<"broadcast">> => 3,<<"speaker">> => 7}))),
    ?assertNot(maps:get('audio-flowing',swarm_device_api:readiness(Active,#{<<"broadcast">> => 4,<<"speaker">> => 8}))),
    NoSink=Active#{audio := #{subscriptions => #{one => #{state => active,playing => true,mix_ready => false,
        transport => #{stats => #{packets => 8}}}}}},
    ?assertNot(maps:get('audio-flowing',swarm_device_api:readiness(NoSink,#{}))),
    ?assertNot(maps:get(ready,swarm_device_api:readiness(Active#{clock := #{state => holdover}}))).

helper_environment_does_not_receive_seed_test() ->
    Old=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED","must-stay-in-parent"),
    try
        Python=case os:find_executable("python3") of false -> os:find_executable("python");P -> P end,
        Port=open_port({spawn_executable,Python},[binary,exit_status,{env,ba_native_env:without_secrets()},
            {args,["-c","import os; assert 'BA_IDENTITY_SEED' not in os.environ; print('scrubbed')"]}]),
        %% Windows Python ends the line with \r\n.
        receive {Port,{data,<<"scrubbed",_/binary>>}} -> ok after 3000 -> error(helper_environment_failed) end,
        receive {Port,{exit_status,0}} -> ok after 3000 -> error(helper_failed) end,
        ?assertEqual("must-stay-in-parent",os:getenv("BA_IDENTITY_SEED"))
    after case Old of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",Old) end end.


devices_command_test() ->
    Spec=ba_cli:spec("/tmp"),
    ?assertMatch({ok,#{count := 100,prefix := "device",reception := "http://127.0.0.1:8080"},["beamaudio","devices"],_},
        argparse:parse(["devices","100","--reception","http://127.0.0.1:8080"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({error,_},argparse:parse(["devices","-1"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{output := "graph",devicename := "monitor"},["beamaudio","monitor"],_},
        argparse:parse(["monitor","--output","graph","--devicename","monitor"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({error,_},argparse:parse(["monitor","--output","table"],Spec,#{progname => "beamaudio"})),
    {ok,Timed,_,_}=argparse:parse(["monitor","--output","graph","--wait","5"],Spec,#{progname => "beamaudio"}),
    ?assertNot(maps:is_key(until,Timed)),
    ?assertEqual(5000,ba_cli:timeout(#{timeout => maps:get(wait,Timed)})),
    Running=["CLI","ba-monitor-AB","device-1","device-3","device-12","device-x","other-2"],
    ?assertEqual({["device-2","device-4"],["device-12"]},ba_cli:devices_plan("device",Running,4)),
    ?assertEqual({[],["device-12","device-3","device-1"]},ba_cli:devices_plan("device",Running,0)),
    ?assertEqual({[],[]},ba_cli:devices_plan("device",["device-1","device-2"],2)),
    ?assertEqual({["Azure-1"],[]},ba_cli:devices_plan("Azure",Running,1)).

%% A record whose VM is gone (killed outside the CLI) is cleared; identity stays.
windows_process_scan_line_endings_test() ->
    ?assertEqual([],ba_cli:process_scan_result("BA_PROCESS_SCAN_OK\r\n")),
    ?assertEqual(["123","456"],ba_cli:process_scan_result("123\r\n456\r\nBA_PROCESS_SCAN_OK\r\n")),
    ?assertEqual(["123"],ba_cli:process_scan_result("123\nBA_PROCESS_SCAN_OK\n")),
    ?assertException(error,process_discovery_failed,ba_cli:process_scan_result("Write-Output BA_PROCESS_SCAN_OK failed\r\n")).

web_recovers_only_a_dead_unchanged_instance_test() ->
    Home=filename:join("/tmp","ba-cli-web-stale-"++integer_to_list(erlang:unique_integer([positive]))),
    Old=os:getenv("BA_CLI_HOME"),os:putenv("BA_CLI_HOME",Home),
    try
        I = <<"0123456789ABCDEF0123456789ABCDEF">>,
        {ok,"web",Dir}=ba_cli_store:reserve("web",false,#{instance => I}),
        {ok,R}=ba_cli_store:read("web"),
        ok=file:write_file(filename:join(Dir,"identity.seed"),<<"kept">>),
        ?assertNot(ba_cli:recover_stale("web",R,fun(_) -> ["123"] end)),
        ?assertEqual({ok,R},ba_cli_store:read("web")),
        Changed=fun(_) -> ba_cli_store:replace(filename:join(Dir,"running.json"),R#{<<"port">> => 12345}),[] end,
        ?assertNot(ba_cli:recover_stale("web",R,Changed)),
        {ok,New}=ba_cli_store:read("web"),
        ?assertException(error,scan_failed,ba_cli:recover_stale("web",New,fun(_) -> error(scan_failed) end)),
        ?assertEqual({ok,New},ba_cli_store:read("web")),
        ?assert(ba_cli:recover_stale("web",New,fun(_) -> [] end)),
        ?assertEqual({error,not_running},ba_cli_store:read("web")),
        ?assertEqual({ok,<<"kept">>},file:read_file(filename:join(Dir,"identity.seed")))
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(Home)
    end.

kill_clears_stale_record_test() ->
    Home=filename:join("/tmp","ba-cli-kill-"++integer_to_list(erlang:unique_integer([positive]))),
    Old=os:getenv("BA_CLI_HOME"),os:putenv("BA_CLI_HOME",Home),
    try
        Instance=binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16))),
        {ok,"stale",Dir}=ba_cli_store:reserve("stale",false,#{instance => list_to_binary(Instance)}),
        ok=file:write_file(filename:join(Dir,"identity.seed"),<<"kept">>),
        ?assertEqual(["stale"],ba_cli_store:names()),
        %% Process discovery is an OS integration concern (PowerShell on Windows).
        %% This unit checks stale-record cleanup after discovery found no VM.
        FindPids=fun(I) -> ?assertEqual(Instance,I),[] end,
        ?assertEqual(gone,ba_cli:kill_process("stale",FindPids)),
        ?assertEqual([],ba_cli_store:names()),
        ?assert(filelib:is_regular(filename:join(Dir,"identity.seed"))),
        ?assertEqual(stopped,ba_cli:kill_process("stale",fun(_) -> error(unexpected_process_search) end))
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(Home)
    end.

select_matches_names_by_regular_expression_test() ->
    ?assert(ba_cli:selected("^test",<<"test1">>)),
    ?assert(ba_cli:selected("/^test[12]$/",<<"test2">>)),
    ?assertNot(ba_cli:selected("^test1$",<<"test2">>)),
    ?assertThrow({cli_error,2,_},ba_cli:selected("(",<<"x">>)).
