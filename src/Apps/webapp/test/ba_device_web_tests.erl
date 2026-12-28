-module(ba_device_web_tests).
-include_lib("eunit/include/eunit.hrl").
-export([request/1]).

web_test_() ->
    {setup,fun setup/0,fun cleanup/1,fun(C) ->
        [?_test(session_and_assets(C)),
         ?_test(origin_and_token(C)),
         ?_test(command_boundary(C)),
         ?_test(open_mode(C)),
         ?_test(preview_is_isolated(C)),
         ?_test(assistant(C)),
         %% The transitional CLI socket bridge is Unix-only. Windows apps use
         %% the direct Device API exercised below.
         case os:type() of {win32,_} -> [];_ -> ?_test(socket_bridge(C)) end,
         ?_test(direct_device(C)),
         ?_test(listener_lifecycle(C))]
    end}.

setup() ->
    %% Tests use their own assets/state; no AVOIN checkout, Reception or hardware.
    Root=filename:absname("../../.."),
    [true=code:add_patha(Path) || Path <- filelib:wildcard(filename:join(Root,"builds/intermediates/control/default/lib/*/ebin"))],
    {ok,_}=application:ensure_all_started(inets),
    {ok,_}=application:ensure_all_started(cowboy),
    Dir=filename:join([Root,"builds/Apps/webapp",
        "test-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))]),
    ok=filelib:ensure_dir(filename:join(Dir,"index.html")),
    ok=file:write_file(filename:join(Dir,"index.html"),<<"<!doctype html><title>Test UI</title>">>),
    ok=file:write_file(filename:join(Dir,"state.mjs"),<<"export const test = true;">>),
    ok=file:write_file(filename:join(Dir,"private.json"),<<"private">>),
    #{dir => Dir}.

cleanup(#{dir := Dir}) ->
    application:stop(ba_device_web),application:stop(ba_device),
    file:del_dir_r(Dir).

start(#{dir := Dir},Extra) ->
    application:stop(ba_device_web),
    application:set_env(ba_device_web,options,maps:merge(#{port => 0,assets => Dir},Extra)),
    {ok,_}=application:ensure_all_started(ba_device_web),
    binary_to_list(ba_device_web_sup:origin()).

request(URL,Method,Path,Body,Headers) ->
    Request=case Method of
        get -> {URL++Path,Headers};
        post -> {URL++Path,Headers,"application/json",Body}
    end,
    {ok,{{_,Code,_},ResponseHeaders,Response}}=
        httpc:request(Method,Request,[{timeout,4000}],[{body_format,binary}]),
    {Code,ResponseHeaders,Response}.
get(URL,Path) -> request(URL,get,Path,<<>>,[]).
token(URL) ->
    {200,_,Body}=get(URL,"/api/session"),maps:get(<<"token">>,json:decode(Body)).
post(URL,Command) ->
    request(URL,post,"/api/command",json:encode(Command),
        [{"x-beam-audio-token",binary_to_list(token(URL))}]).
status({Code,_,_}) -> Code.

session_and_assets(C) ->
    URL=start(C,#{}),
    {200,_,Session}=get(URL,"/api/session"),
    ?assertEqual(<<"device">>,maps:get(<<"mode">>,json:decode(Session))),
    {200,Headers,_}=get(URL,"/state.mjs"),
    ?assertEqual("application/javascript",proplists:get_value("content-type",Headers)),
    ?assertEqual("no-store",proplists:get_value("cache-control",Headers)),
    ?assert(string:find(proplists:get_value("content-security-policy",Headers),"frame-ancestors 'self'")=/=nomatch),
    lists:foreach(fun(Path) -> ?assertEqual(404,status(get(URL,Path))) end,
        ["/private.json","/../private.json","/%2e%2e/private.json","/.hidden.js","/api/nodes","/nested/state.mjs"]),
    ?assertEqual(503,status(post(URL,#{method => snapshot}))).

origin_and_token(C) ->
    URL=start(C,#{}),Token=binary_to_list(token(URL)),
    ?assertEqual(403,status(request(URL,post,"/api/command",<<"{}">>,[]))),
    ?assertEqual(403,status(request(URL,post,"/api/command",<<"{}">>,[{"x-beam-audio-token","wrong"}]))),
    ?assertEqual(403,status(request(URL,get,"/api/session",<<>>,[{"host","attacker.example"}]))),
    ?assertEqual(403,status(request(URL,get,"/api/session",<<>>,[{"origin","https://other.example"}]))),
    ?assertEqual(403,status(request(URL,post,"/api/command",<<"{}">>,
        [{"x-beam-audio-token",Token},{"sec-fetch-site","cross-site"}]))).

%% Open mode serves any Host, but only the page itself may command.
open_mode(C) ->
    URL=start(C,#{open => true}),
    ?assertEqual(200,status(request(URL,get,"/api/session",<<>>,[{"host","lab.example:8766"}]))),
    ?assertEqual(200,status(request(URL,get,"/api/session",<<>>,[{"host","lab.example:8766"},
        {"origin","http://lab.example:8766"}]))),
    ?assertEqual(403,status(request(URL,get,"/api/session",<<>>,[{"host","lab.example:8766"},
        {"origin","http://attacker.example"}]))),
    ?assertEqual(403,status(request(URL,get,"/api/session",<<>>,[{"sec-fetch-site","cross-site"}]))),
    %% Closed again by default.
    URL2=start(C,#{}),
    ?assertEqual(403,status(request(URL2,get,"/api/session",<<>>,[{"host","lab.example:8766"}]))).

command_boundary(C) ->
    URL=start(C,#{}),Token=binary_to_list(token(URL)),
    lists:foreach(fun(Command) -> ?assertEqual(400,status(post(URL,Command))) end,
        [#{method => kill},#{method => stop},#{method => snapshot,instance => <<"injected">>},
         #{method => #{}},[],#{method => <<"arbitrary_rpc">>}]),
    ?assertEqual(400,status(request(URL,post,"/api/command",<<"{broken">>,[{"x-beam-audio-token",Token}]))),
    ?assertEqual(413,status(post(URL,#{method => snapshot,padding => binary:copy(<<"x">>,17000)}))),
    {ok,{{_,415,_},_,_}}=httpc:request(post,
        {URL++"/api/command",[{"x-beam-audio-token",Token}],"text/plain","{}"},[],[]),
    %% Chunked transfer has no Content-Length; the actual body is still bounded.
    Port=list_to_integer(lists:last(string:split(URL,":",all))),
    {ok,S}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],1000),
    try
        ok=gen_tcp:send(S,["POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:",integer_to_list(Port),
            "\r\nContent-Type: application/json\r\nX-BEAM-Audio-Token: ",Token,
            "\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4268\r\n",
            binary:copy(<<"x">>,17000),"\r\n0\r\n\r\n"]),
        {ok,Reply}=gen_tcp:recv(S,0,3000),
        ?assertMatch(<<"HTTP/1.1 413",_/binary>>,Reply)
    after gen_tcp:close(S) end.

preview_is_isolated(C) ->
    %% Even an invalid supplied socket record is never read in preview mode.
    URL=start(C,#{mode => preview,record => "does-not-exist"}),
    {200,_,Session}=get(URL,"/api/session"),
    ?assertEqual(<<"preview">>,maps:get(<<"mode">>,json:decode(Session))),
    ?assertEqual(409,status(post(URL,#{method => create_session}))).

%% A stand-in for the host app's assistant (ai_handler).
request(#{<<"action">> := Action}) -> #{ok => true,text => Action,tools => []}.

assistant(C) ->
    AI=fun(URL,Token,Body) -> request(URL,post,"/api/ai",Body,[{"x-beam-audio-token",Token}]) end,
    Offered=fun(URL) -> {200,_,B}=get(URL,"/api/session"),maps:get(<<"ai">>,json:decode(B)) end,
    application:unset_env(ba_device_web,ai_handler),
    URL0=start(C,#{}),
    ?assertNot(Offered(URL0)),
    ?assertEqual(404,status(AI(URL0,binary_to_list(token(URL0)),<<"{}">>))),
    application:set_env(ba_device_web,ai_handler,?MODULE),
    try
        URL=start(C,#{}),Token=binary_to_list(token(URL)),
        ?assert(Offered(URL)),
        {200,_,Reply}=AI(URL,Token,json:encode(#{action => <<"status">>,padding => binary:copy(<<"x">>,40000)})),
        ?assertEqual(#{<<"ok">> => true,<<"text">> => <<"status">>,<<"tools">> => []},json:decode(Reply)),
        ?assertEqual(403,status(AI(URL,"wrong",<<"{}">>))),
        ?assertEqual(400,status(AI(URL,Token,<<"[]">>))),
        ?assertEqual(413,status(AI(URL,Token,binary:copy(<<"x">>,600000)))),
        %% Never on an open listener or in preview.
        URL2=start(C,#{open => true}),
        ?assertNot(Offered(URL2)),
        ?assertEqual(404,status(AI(URL2,binary_to_list(token(URL2)),<<"{}">>))),
        URL3=start(C,#{mode => preview}),
        ?assertNot(Offered(URL3))
    after application:unset_env(ba_device_web,ai_handler) end.

socket_bridge(#{dir := Dir}=C) ->
    %% Unix-domain socket paths have a short OS limit; checkout paths may exceed it.
    Path="/tmp/ba-device-web-"++integer_to_list(erlang:unique_integer([positive]))++".sock",
    Record=filename:join(Dir,"running.json"),
    {ok,L}=gen_tcp:listen(0,[local,binary,{ifaddr,{local,Path}},{packet,line},{active,false}]),
    %% As a running Device writes it: the socket path is a JSON string.
    ok=file:write_file(Record,json:encode(#{socket => list_to_binary(Path),instance => <<"private-instance">>})),
    Parent=self(),
    Worker=spawn_monitor(fun() ->
        {ok,S}=gen_tcp:accept(L,3000),
        {ok,Bytes}=gen_tcp:recv(S,0,3000),
        Parent ! {received,json:decode(Bytes)},
        ok=gen_tcp:send(S,[json:encode(#{error => null,device => <<"test-device">>,
            managed => #{name => <<"Studio">>,instance => <<"private-instance">>,os_pid => <<"123">>}}),$\n]),
        gen_tcp:close(S)
    end),
    try
        URL=start(C,#{record => Record}),
        {200,_,Body}=post(URL,#{method => snapshot,request_id => <<"ui-request">>}),
        Reply=json:decode(Body),
        ?assertEqual(<<"test-device">>,maps:get(<<"device">>,Reply)),
        ?assertEqual(#{<<"name">> => <<"Studio">>},maps:get(<<"managed">>,Reply)),
        receive {received,Seen} ->
            ?assertEqual(<<"private-instance">>,maps:get(<<"instance">>,Seen)),
            ?assertEqual(<<"ui-request">>,maps:get(<<"request_id">>,Seen))
        after 3000 -> error(no_socket_request) end,
        {Pid,Ref}=Worker,
        receive {'DOWN',Ref,process,Pid,normal} -> ok after 3000 -> error(socket_worker_failed) end,
        %% A changed running record must not silently reuse the old credential.
        ok=file:write_file(Record,<<"invalid">>),
        ?assertEqual(503,status(post(URL,#{method => snapshot})))
    after gen_tcp:close(L),file:delete(Path) end.

direct_device(#{dir := Dir}=C) ->
    Old=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    os:putenv("BA_STATE_DIR",Dir),
    os:putenv("BA_IDENTITY_SEED",binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(32)))),
    application:load(ba_device),
    application:set_env(ba_device,audio_automation,false),
    try
        {ok,_}=beamaudio:start(),
        URL=start(C,#{}),
        NativeListRequest = <<"native-list-request">>,
        NativeList = json:decode(ba_bridge:request(json:encode(
            #{method => list_sessions,request_id => NativeListRequest}))),
        ?assertEqual(NativeListRequest,maps:get(<<"request_id">>,NativeList)),
        ?assertEqual(1,length(maps:get(<<"sessions">>,NativeList))),
        NativeCreateRequest = <<"native-create-request">>,
        NativeCreated = json:decode(ba_bridge:request(json:encode(
            #{method => new_session,request_id => NativeCreateRequest}))),
        ?assertEqual(NativeCreateRequest,maps:get(<<"request_id">>,NativeCreated)),
        NativeTab = maps:get(<<"session_id">>,NativeCreated),
        ?assertEqual(2,length(maps:get(<<"sessions">>,NativeCreated))),
        NativeCloseRequest = <<"native-close-request">>,
        NativeClosed = json:decode(ba_bridge:request(json:encode(
            #{method => close_session,session => NativeTab,request_id => NativeCloseRequest}))),
        ?assertEqual(NativeCloseRequest,maps:get(<<"request_id">>,NativeClosed)),
        ?assertEqual(1,length(maps:get(<<"sessions">>,NativeClosed))),
        {200,_,Body}=post(URL,#{method => snapshot}),
        Snapshot=json:decode(Body),
        [?assertEqual(200,status(post(URL,Command))) || Command <-
            [#{method => request_privilege,privilege => on_air},#{method => grant_privilege,device => <<"unknown">>,privilege => on_air},
             #{method => take_privilege,device => <<"unknown">>,privilege => on_air},
             #{method => forget_device,device => <<"unknown">>},#{method => ban_device,device => <<"unknown">>,banned => true}]],
        ?assertEqual(<<"idle">>,maps:get(<<"state">>,maps:get(<<"session">>,Snapshot))),
        ?assertNot(maps:is_key(<<"managed">>,Snapshot)),
        {200,_,Changed}=post(URL,#{method => capability,capability => microphone,enabled => true}),
        ?assertEqual(true,maps:get(<<"microphone">>,maps:get(<<"consent">>,json:decode(Changed)))),
        ?assertEqual(true,maps:get(microphone,swarm_device_config:consent())),
        ?assertEqual(undefined,whereis(ba_session_device_handler)),
        [#{<<"id">> := FirstTab}|_]=maps:get(<<"sessions">>,NativeClosed),
        Monitor=swarm_session_scope:run(FirstTab,fun() -> swarm_monitor:snapshot(#{metrics => false,plain => []}) end),
        ?assertMatch([#{local := true,state := idle}],maps:get(devices,Monitor)),
        {200,_,Undone}=post(URL,#{method => undo}),
        ?assertEqual(false,maps:get(<<"microphone">>,maps:get(<<"consent">>,json:decode(Undone)))),
        CreateRequest = <<"new-tab-request">>,
        {200,_,Added}=post(URL,#{method => new_session,request_id => CreateRequest}),
        AddedReply=json:decode(Added),
        ?assertEqual(CreateRequest,maps:get(<<"request_id">>,AddedReply)),
        Tab=maps:get(<<"session_id">>,AddedReply),
        ListRequest = <<"list-tabs-request">>,
        {200,_,Listing}=post(URL,#{method => list_sessions,request_id => ListRequest}),
        ListingReply=json:decode(Listing),
        ?assertEqual(ListRequest,maps:get(<<"request_id">>,ListingReply)),
        ?assertEqual(2,length(maps:get(<<"sessions">>,ListingReply))),
        {200,_,Scoped}=post(URL,#{method => capability,session => Tab,capability => microphone,enabled => true}),
        ?assertEqual(true,maps:get(<<"microphone">>,maps:get(<<"consent">>,json:decode(Scoped)))),
        %% Resource consent is Device-wide, shared by all Session clients.
        ?assertEqual(true,maps:get(microphone,swarm_device_config:consent())),
        CloseRequest = <<"close-tab-request">>,
        {200,_,Closed}=post(URL,#{method => close_session,session => Tab,request_id => CloseRequest}),
        ClosedReply=json:decode(Closed),
        ?assertEqual(CloseRequest,maps:get(<<"request_id">>,ClosedReply)),
        ?assertEqual(1,length(maps:get(<<"sessions">>,ClosedReply))),
        MissingRequest = <<"closed-tab-request">>,
        {200,_,Missing}=post(URL,#{method => snapshot,session => Tab,request_id => MissingRequest}),
        MissingReply=json:decode(Missing),
        ?assertEqual(MissingRequest,maps:get(<<"request_id">>,MissingReply)),
        ?assertEqual(<<"No open Session.">>,maps:get(<<"error">>,MissingReply))
    after
        application:stop(ba_device),
        lists:foreach(fun({K,false}) -> os:unsetenv(K);({K,V}) -> os:putenv(K,V) end,Old)
    end.

listener_lifecycle(C) ->
    URL=start(C,#{}),OldToken=token(URL),
    ?assertEqual(list_to_binary(URL),persistent_term:get({ba_device_web,origin})),
    %% The listener is supervised beneath the optional application.
    [{_,Pid,supervisor,_}]=supervisor:which_children(ba_device_web_sup),
    Ref=erlang:monitor(process,Pid),
    ok=application:stop(ba_device_web),
    ?assertEqual(undefined,persistent_term:get({ba_device_web,origin},undefined)),
    receive {'DOWN',Ref,process,Pid,_} -> ok after 1000 -> error(listener_survived_stop) end,
    ?assertMatch({error,_},httpc:request(get,{URL++"/api/session",[]},[{timeout,500}],[])),
    NewURL=start(C,#{}),
    ?assertNotEqual(OldToken,token(NewURL)),
    ?assertEqual(403,status(request(NewURL,post,"/api/command",<<"{}">>,
        [{"x-beam-audio-token",binary_to_list(OldToken)}]))).
