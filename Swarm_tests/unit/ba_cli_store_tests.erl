-module(ba_cli_store_tests).
-include_lib("eunit/include/eunit.hrl").
monitor_session_memory_test() ->
    Old=os:getenv("BA_CLI_HOME"),
    D=filename:join("/tmp","ba-cli-memory-"++integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("BA_CLI_HOME",D),
    try
        ?assertEqual({error,enoent},ba_cli_store:last_session()),
        ok=ba_cli_store:remember_session(<<"first-private-invitation">>),
        ok=ba_cli_store:remember_session(<<"last-private-invitation">>),
        ?assertEqual({ok,<<"last-private-invitation">>},ba_cli_store:last_session()),
        ?assertEqual([],ba_cli_store:names()),
        ok=file:write_file(filename:join(D,"monitor.json"),<<"broken">>),
        ?assertEqual({error,invalid_session},ba_cli_store:last_session())
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(D)
    end.
reserve_test() ->
    Old=os:getenv("BA_CLI_HOME"),
    D=filename:join("/tmp","ba-cli-slots-"++integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("BA_CLI_HOME",D),
    try
        R=#{instance => <<"TEST">>,socket => <<"unused">>},
        {ok,"AVOIN",_}=ba_cli_store:reserve("AVOIN",true,R),
        ?assertEqual({error,already_running},ba_cli_store:reserve("AVOIN",false,R)),
        Parent=self(),
        [spawn(fun() -> Parent ! {reserved,ba_cli_store:reserve("AVOIN",true,R)} end) || _ <- lists:seq(1,4)],
        Names=[receive {reserved,{ok,N,_}} -> N after 2000 -> error(timeout) end || _ <- lists:seq(1,4)],
        ?assertEqual(["AVOIN-2","AVOIN-3","AVOIN-4","AVOIN-5"],lists:sort(Names)),
        {ok,#{<<"name">> := <<"AVOIN">>}}=ba_cli_store:read("AVOIN")
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(D)
    end.

existing_default_identity_test() ->
    Old=os:getenv("BA_CLI_HOME"),
    %% As the store returns it: on Windows an absolute path names its drive.
    Home=filename:absname("/tmp/ba-cli-rename-"++integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("BA_CLI_HOME",Home),
    try
        Legacy=filename:join(Home,"OpenSound"),
        ok=filelib:ensure_dir(filename:join(Legacy,"identity.seed")),
        Key=ba_cli_store:identity(Legacy),
        R=#{instance => <<"TEST">>,socket => <<"unused">>},
        {ok,"AVOIN",Legacy}=ba_cli_store:reserve("AVOIN",false,R),
        ?assertEqual(Key,ba_cli_store:identity(ba_cli_store:default_dir(Home))),
        ?assertEqual(["AVOIN"],ba_cli_store:names()),
        ?assertEqual({error,already_running},ba_cli_store:reserve("AVOIN",false,R)),
        ok=ba_cli_store:remove_records("AVOIN"),
        ok=file:make_dir(filename:join(Home,"AVOIN")),
        ?assertEqual(filename:join(Home,"AVOIN"),ba_cli_store:default_dir(Home))
    after
        case Old of false -> os:unsetenv("BA_CLI_HOME");_ -> os:putenv("BA_CLI_HOME",Old) end,
        file:del_dir_r(Home)
    end.
