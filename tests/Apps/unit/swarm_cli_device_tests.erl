-module(swarm_cli_device_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1]).

%% A broken local endpoint must not strand the otherwise healthy Device/web app.
endpoint_restart_keeps_its_instance_record_test() ->
    Base=case os:getenv("TEMP") of false -> "/tmp";P -> P end,
    Dir=filename:join(Base,"ba-cli-restart-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),Record=filename:join(Dir,"running.json"),
    C=#{dir => Dir,<<"name">> => <<"Test">>,<<"instance">> => <<"fixture">>,startup_error => null},
    ok=ba_cli_store:write(Record,maps:with([<<"name">>,<<"instance">>],C)),
    {ok,Sup}=supervisor:start_link(?MODULE,C),unlink(Sup),
    try
        [{swarm_cli_device,Old,_,_}]=supervisor:which_children(Sup),
        #{acceptor := Acceptor}=sys:get_state(Old),exit(Acceptor,kill),
        await_replacement(Sup,Old,100),
        {ok,B}=file:read_file(Record),R=json:decode(B),
        ?assertEqual(<<"fixture">>,maps:get(<<"instance">>,R)),
        ?assertMatch({ok,#{<<"error">> := <<"Device instance mismatch.">>}},
            swarm_cli_device:call(R#{<<"instance">> := <<"wrong">>},#{<<"method">> => <<"snapshot">>}))
    after
        Ref=monitor(process,Sup),exit(Sup,shutdown),
        receive {'DOWN',Ref,process,Sup,_} -> ok after 1000 -> error(supervisor_stop_timeout) end,
        file:del_dir_r(Dir)
    end.

web_assets_are_reconfigured_for_running_device_test_() ->
    Root=filename:absname("."),
    case filelib:wildcard(filename:join([Root,"builds","Apps","webapp","default","lib","*","ebin"])) of
        [] -> [];
        _ -> ?_test(web_assets_are_reconfigured_for_running_device(Root))
    end.

web_assets_are_reconfigured_for_running_device(Root) ->
    Base=case os:getenv("TEMP") of false -> "/tmp";P -> P end,
    Dir=filename:join(Base,"ba-cli-web-assets-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),
    Assets1=filename:join(Dir,"first"),Assets2=filename:join(Dir,"second"),
    ok=filelib:ensure_dir(filename:join(Assets1,"index.html")),
    ok=filelib:ensure_dir(filename:join(Assets2,"index.html")),
    ok=file:write_file(filename:join(Assets1,"index.html"),<<"<!doctype html><title>First UI</title>">>),
    ok=file:write_file(filename:join(Assets2,"index.html"),<<"<!doctype html><title>Second UI</title>">>),
    Instance = <<"web-assets-fixture">>,
    Record=filename:join(Dir,"running.json"),
    ok=ba_cli_store:write(Record,#{<<"instance">> => Instance,<<"name">> => <<"Test">>}),
    Config=#{dir => Dir,root => Root,<<"name">> => <<"Test">>,<<"instance">> => Instance,startup_error => null},
    {ok,Pid}=swarm_cli_device:start_link(Config),
    try
        {ok,_}=application:ensure_all_started(inets),
        {ok,B}=file:read_file(Record),Endpoint=json:decode(B),
        Request=fun(Options) ->
            {ok,Reply}=swarm_cli_device:call(Endpoint,Options#{<<"method">> => <<"start_web">>}),
            ?assertEqual(null,maps:get(<<"error">>,Reply)),
            maps:get(<<"web_url">>,maps:get(<<"managed">>,Reply))
        end,
        Start=fun(Assets) -> Request(#{<<"assets">> => list_to_binary(Assets),<<"port">> => 0}) end,
        URL1=Start(Assets1),
        ?assertNotEqual(nomatch,binary:match(fetch_web_page(URL1),<<"First UI">>)),
        URL2=Start(Assets2),
        ?assertNotEqual(nomatch,binary:match(fetch_web_page(URL2),<<"Second UI">>)),
        %% What a request leaves out stays as it is.
        ?assertEqual(URL2,Request(#{<<"port">> => 0})),
        ?assertNotEqual(nomatch,binary:match(fetch_web_page(URL2),<<"Second UI">>))
    after
        _=application:stop(ba_device_web),
        unlink(Pid),gen_server:stop(Pid),file:del_dir_r(Dir)
    end.

fetch_web_page(URL) ->
    {ok,{{_,200,_},_,Body}}=httpc:request(get,{binary_to_list(URL),[]},
        [{timeout,4000}],[{body_format,binary}]),
    Body.

%% One caller that never finishes must not keep the others waiting.
stuck_caller_does_not_block_others_test() ->
    Path=filename:join("/tmp","ba-cli-stuck-"++integer_to_list(erlang:unique_integer([positive]))++".sock"),
    Dir=filename:rootname(Path),ok=file:make_dir(Dir),
    ok=ba_cli_store:write(filename:join(Dir,"running.json"),#{<<"instance">> => <<"fixture">>}),
    Endpoint=case os:type() of {win32,_} -> #{};_ -> #{<<"socket">> => list_to_binary(Path)} end,
    {ok,Pid}=swarm_cli_device:start_link(Endpoint#{dir => Dir,<<"name">> => <<"Test">>,<<"instance">> => <<"fixture">>,startup_error => null}),
    try
        {ok,B}=file:read_file(filename:join(Dir,"running.json")),R=maps:merge(json:decode(B),Endpoint),
        Stuck=[begin {ok,S}=case R of
            #{<<"socket">> := _} -> gen_tcp:connect({local,Path},0,[local,binary,{active,false}]);
            #{<<"port">> := Port} -> gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}])
        end,S end || _ <- lists:seq(1,3)],
        {Us,Reply}=timer:tc(fun() -> swarm_cli_device:call(R#{<<"instance">> := <<"wrong">>},#{<<"method">> => <<"snapshot">>}) end),
        ?assertMatch({ok,#{<<"error">> := <<"Device instance mismatch.">>}},Reply),
        ?assert(Us<1000000),
        [gen_tcp:close(S) || S <- Stuck]
    after
        unlink(Pid),gen_server:stop(Pid),file:del_dir_r(Dir)
    end.
init(C) -> {ok,{#{strategy => one_for_one,intensity => 5,period => 10},[swarm_cli_device:child_spec(C)]}}.
await_replacement(_,_,0) -> error(endpoint_not_restarted);
await_replacement(Sup,Old,N) ->
    case supervisor:which_children(Sup) of
        [{swarm_cli_device,New,_,_}] when is_pid(New),New=/=Old -> ok;
        _ -> receive after 10 -> ok end,await_replacement(Sup,Old,N-1)
    end.

large_fragmented_reply_test() ->
    Reply=#{<<"devices">> => binary:copy(<<"device metrics ">>,10000)},
    Wire=iolist_to_binary([json:encode(Reply),$\n]),
    <<First:4096/binary,Rest/binary>>=Wire,
    ?assertEqual({ok,Reply},local_reply([First,Rest])).

list_reply_accepts_ten_thousand_device_rows_test() ->
    Label=binary:copy(<<"a">>,240),
    Rows=[#{<<"id">> => N,<<"name">> => Label} || N <- lists:seq(1,10000)],
    Reply=#{<<"devices">> => Rows},
    Wire=iolist_to_binary([json:encode(Reply),$\n]),
    ?assert(byte_size(Wire)>2000000),
    ?assertEqual({ok,Reply},local_reply([Wire],#{<<"method">> => <<"session_devices">>})).

malformed_reply_is_an_error_test() ->
    ?assertEqual({error,invalid_response},local_reply([<<"{\"devices\":\n">>])).

%% The same endpoint kinds as swarm_cli_device: a Unix socket, or on Windows a
%% loopback port named in the process record.
local_reply(Chunks) -> local_reply(Chunks,#{<<"method">> => <<"monitor">>}).
local_reply(Chunks,Request) ->
    {L,Record,Path}=case os:type() of
        {win32,_} ->
            {ok,Lw}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{packet,line},{active,false}]),{ok,Port}=inet:port(Lw),
            {Lw,#{<<"port">> => Port},undefined};
        _ ->
            P0=filename:join("/tmp","ba-cli-reply-"++integer_to_list(erlang:unique_integer([positive]))++".sock"),
            {ok,Lu}=gen_tcp:listen(0,[local,binary,{ifaddr,{local,P0}},{packet,line},{active,false}]),
            {Lu,#{<<"socket">> => list_to_binary(P0)},P0}
    end,
    {Pid,Ref}=spawn_monitor(fun() ->
        {ok,S}=gen_tcp:accept(L),
        {ok,_}=gen_tcp:recv(S,0,1000),
        [begin ok=gen_tcp:send(S,B),receive after 5 -> ok end end || B <- Chunks],
        gen_tcp:close(S)
    end),
    try
        swarm_cli_device:call(Record#{<<"instance">> => <<"fixture">>},Request)
    after
        gen_tcp:close(L),case Path of undefined -> ok;_ -> file:delete(Path) end,
        receive {'DOWN',Ref,process,Pid,normal} -> ok;
                {'DOWN',Ref,process,Pid,Reason} -> error({reply_fixture_failed,Reason})
        after 1000 -> exit(Pid,kill),error(reply_fixture_timeout) end
    end.

collection_disconnect_stops_local_waiter_test() ->
    Socket=make_ref(),
    {Pid,Ref}=spawn_monitor(fun() -> receive wait -> ok end end),
    Down=monitor(process,Pid),
    self()!{tcp_closed,Socket},
    ?assertError(closed,swarm_cli_device:wait_for_collection(Socket,Pid,Ref)),
    receive {'DOWN',Down,process,Pid,killed} -> ok after 1000 -> error(worker_survived_disconnect) end.

collection_result_is_preserved_test() ->
    {Pid,Ref}=spawn_monitor(fun() -> exit({collection_reply,#{result => ok}}) end),
    ?assertEqual(#{result => ok},swarm_cli_device:wait_for_collection(make_ref(),Pid,Ref)).

only_collection_requests_are_cancelled_on_disconnect_test() ->
    ?assert(swarm_sessions:cancellable_collection(#{<<"method">> => <<"session_report">>})),
    ?assert(swarm_sessions:cancellable_collection(#{<<"method">> => <<"inspect">>})),
    [?assertNot(swarm_sessions:cancellable_collection(#{<<"method">> => M})) ||
        M <- [<<"audio_control">>,<<"offset">>,<<"join_session">>,<<"silence">>]].
