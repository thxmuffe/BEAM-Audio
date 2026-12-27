-module(ba_assistant_tests).
-include_lib("eunit/include/eunit.hrl").

-define(USER,#{<<"role">> => <<"user">>,<<"content">> => <<"hi">>}).

%% RFC 7636 S256: base64url(SHA-256(verifier)), no padding.
challenge_test() ->
    ?assertEqual("C20YhToucnCwNfbIoXCOuC2bOWDl0fO5SlPDb2R0s48",
                 ba_assistant:challenge("dBjftJeZ4CVP-mJ92K9Z0Y9xJ3NsBe4YUFlwT6tHXoQ")).

messages_test() ->
    ?assertEqual([?USER],ba_assistant:messages([?USER])),
    [?assertThrow({ai,_},ba_assistant:messages(T)) || T <-
        [[],[#{<<"role">> => <<"system">>,<<"content">> => <<"x">>}],
         [#{<<"role">> => <<"assistant">>,<<"content">> => <<"x">>}],
         [#{<<"role">> => <<"user">>,<<"content">> => binary:copy(<<"a">>,65537)}],
         lists:duplicate(41,?USER),not_a_list]].

%% The page's spec names the tools; a call returns its arguments for the page
%% to run (the Device checks them again).
tools_test() ->
    Spec=ba_assistant:spec(#{<<"spec">> => ba_assistant_tools:spec()}),
    ?assertMatch([#{<<"type">> := <<"function">>,<<"function">> := #{<<"name">> := <<"device">>}}|_],ba_assistant:chat_tools(Spec)),
    ?assertEqual([#{<<"name">> => <<"device">>,<<"arguments">> => #{<<"method">> => <<"snapshot">>,<<"params">> => #{}}}],
                 ba_assistant:tools([{<<"device">>,<<"{\"method\":\"snapshot\",\"params\":{}}">>}],Spec)),
    [?assertThrow({ai,_},ba_assistant:tools(C,Spec)) || C <-
        [[{<<"device">>,<<"[1]">>}],[{<<"device">>,<<"not json">>}],[{<<"shell">>,<<"{}">>}],
         lists:duplicate(5,{<<"wait_for_chat">>,<<"{\"seconds\":1}">>}),[]]],
    ?assertEqual([],maps:get(tools,ba_assistant:spec(#{}))),
    ?assertThrow({ai,_},ba_assistant:spec(#{<<"spec">> => #{<<"instructions">> => <<"x">>,<<"tools">> => [#{}]}})).

callback_test() ->
    Req=fun(Path,Host) -> <<"GET ",Path/binary," HTTP/1.1\r\nHost: ",Host/binary,"\r\n\r\n">> end,
    Local= <<"127.0.0.1:5000">>,
    ?assertEqual({ok,<<"abc">>},ba_assistant:callback(Req(<<"/auth/callback/ST?code=abc">>,Local),5000,"ST")),
    ?assertEqual(ignore,ba_assistant:callback(Req(<<"/auth/callback/OTHER?code=abc">>,Local),5000,"ST")),
    ?assertEqual(ignore,ba_assistant:callback(Req(<<"/auth/callback/ST?code=abc">>,<<"evil.example:5000">>),5000,"ST")),
    ?assertEqual(ignore,ba_assistant:callback(Req(<<"/favicon.ico">>,Local),5000,"ST")),
    ?assertThrow({ai,_},ba_assistant:callback(Req(<<"/auth/callback/ST?error=denied">>,Local),5000,"ST")),
    ?assertThrow({ai,_},ba_assistant:callback(Req(<<"/auth/callback/ST?code=a&code=b">>,Local),5000,"ST")).

requests_test_() ->
    {setup,fun() ->
        Dir=filename:join(os:getenv("TEMP",os:getenv("TMPDIR","/tmp")),
            "ba-assistant-"++integer_to_list(erlang:unique_integer([positive]))),
        ok=filelib:ensure_dir(filename:join(Dir,"x")),
        Old=os:getenv("BA_STATE_DIR"),os:putenv("BA_STATE_DIR",Dir),{Dir,Old}
    end,fun({Dir,Old}) ->
        case Old of false -> os:unsetenv("BA_STATE_DIR");_ -> os:putenv("BA_STATE_DIR",Old) end,
        file:del_dir_r(Dir)
    end,[?_test(requests()),?_test(sign_in())]}.

requests() ->
    R=fun(M) -> ba_assistant:request(M) end,
    ?assertMatch(#{ok := false,text := <<"Unknown AI provider.">>},R(#{<<"provider">> => <<"other">>})),
    ?assertMatch(#{ok := false},R(#{<<"action">> => <<"status">>})),
    ?assertMatch(#{ok := false,text := <<"Invalid AI request.">>},R(nope)),
    true=register(ba_assistant,self()),
    ?assertMatch(#{text := <<"Another AI request is in progress.">>},R(#{<<"provider">> => <<"ollama">>})),
    unregister(ba_assistant),
    Router=#{<<"provider">> => <<"openrouter">>},
    ?assertMatch(#{ok := true,text := <<"OpenRouter signed out · "/utf8,_/binary>>},R(Router#{<<"action">> => <<"status">>})),
    ?assertMatch(#{ok := true,text := <<"OpenRouter key saved · "/utf8,_/binary>>},
                 R(Router#{<<"action">> => <<"status">>,<<"key">> => <<"k">>})),
    ?assertMatch(#{ok := false,text := <<"Use /ai login openrouter first.">>},R(Router#{<<"action">> => <<"ask">>,<<"turns">> => [?USER]})),
    %% With a saved key, initialize selects the free model without a sign-in.
    Ready=R(Router#{<<"action">> => <<"initialize">>,<<"key">> => <<"k">>}),
    ?assertMatch(#{ok := true,text := <<"OpenRouter Free ready.">>},Ready),
    ?assertNot(maps:is_key(open,Ready) orelse maps:is_key(store,Ready)),
    ?assertMatch(#{ok := true,text := <<"OpenRouter key saved · openrouter/free"/utf8>>},
                 R(Router#{<<"action">> => <<"status">>,<<"key">> => <<"k">>})),
    ?assertMatch(#{ok := true,forget := true},R(Router#{<<"action">> => <<"logout">>,<<"key">> => <<"k">>})),
    ?assertMatch(#{ok := true,text := <<"Ollama on this Device · Choose a model with /ai models"/utf8>>},
                 R(#{<<"provider">> => <<"ollama">>,<<"action">> => <<"status">>})),
    ?assertMatch(#{ok := false,text := <<"Choose a model first",_/binary>>},
                 R(#{<<"provider">> => <<"ollama">>,<<"action">> => <<"ask">>,<<"turns">> => [?USER]})).

%% An Erlang host: the sign-in opens the browser, the callback finishes the
%% second request. A declined sign-in stores nothing and reaches no provider.
sign_in() ->
    Self=self(),
    Open=fun(URL) ->
        #{query := Query}=uri_string:parse(URL),
        Fields=maps:from_list(uri_string:dissect_query(Query)),
        ?assertEqual(<<"S256">>,maps:get(<<"code_challenge_method">>,Fields)),
        Callback=binary_to_list(maps:get(<<"callback_url">>,Fields)),
        #{port := Port}=uri_string:parse(Callback),
        spawn(fun() ->
            {ok,S}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],2000),
            #{path := Path}=uri_string:parse(Callback),
            %% An unrelated request first: it is answered and ignored.
            ok=gen_tcp:send(S,["GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1:",integer_to_list(Port),"\r\n\r\n"]),
            {ok,<<"HTTP/1.1 400",_/binary>>}=gen_tcp:recv(S,0,2000),gen_tcp:close(S),
            {ok,S2}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],2000),
            ok=gen_tcp:send(S2,["GET ",Path,"?error=access_denied HTTP/1.1\r\nHost: 127.0.0.1:",integer_to_list(Port),"\r\n\r\n"]),
            Self ! {answered,gen_tcp:recv(S2,0,2000)}
        end),
        ok
    end,
    Host=#{load => fun() -> undefined end,store => fun(K) -> Self ! {stored,K} end,open => Open},
    Reply=ba_assistant:run(#{<<"provider">> => <<"openrouter">>,<<"action">> => <<"login">>,
                             <<"key">> => <<"page-supplied">>,<<"attempt">> => <<"page-supplied">>},Host),
    ?assertEqual(#{ok => false,text => <<"Sign-in was declined or cancelled.">>,tools => []},Reply),
    receive {answered,{ok,<<"HTTP/1.1 400",_/binary>>}} -> ok after 2000 -> error(no_callback_answer) end,
    receive {stored,_} -> error(stored_without_sign_in) after 0 -> ok end,
    %% A waiting request for another attempt is refused.
    ?assertMatch(#{ok := false},ba_assistant:request(#{<<"provider">> => <<"openrouter">>,<<"action">> => <<"login">>,
                                                       <<"attempt">> => <<"unknown">>})).

%% An app host: ChatGPT's client asks it to save and to open the browser, one
%% reply at a time, and goes on only when the attempt comes back.
chatgpt_app_test() ->
    Login=#{<<"provider">> => <<"chatgpt">>,<<"action">> => <<"login">>,<<"key">> => null},
    R=fun ba_assistant:request/1,
    #{ok := true,store := Saved,attempt := Save}=First=R(Login),
    ?assertNot(maps:is_key(open,First)),
    ?assertMatch(#{<<"host">> := <<"urn:uuid:",_/binary>>,<<"registrations">> := []},json:decode(Saved)),
    ?assertMatch(#{ok := false,text := <<"Another AI request is in progress.">>},R(Login)),
    #{open := URL,attempt := Browse}=R(Login#{<<"attempt">> => Save}),
    #{host := <<"auth.openai.com">>,query := Query}=uri_string:parse(URL),
    Fields=maps:from_list(uri_string:dissect_query(Query)),
    #{port := Port,path := Path}=uri_string:parse(maps:get(<<"redirect_uri">>,Fields)),
    {ok,S}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],2000),
    ok=gen_tcp:send(S,["GET ",Path,"?error=access_denied&state=",maps:get(<<"state">>,Fields),
                       " HTTP/1.1\r\nHost: 127.0.0.1:",integer_to_list(Port),"\r\n\r\n"]),
    ?assertEqual(#{ok => false,text => <<"Sign-in was declined or cancelled.">>,tools => []},R(Login#{<<"attempt">> => Browse})),
    gen_tcp:close(S),
    ?assertMatch(#{ok := false},R(Login#{<<"attempt">> => Browse})),
    %% The saved login is what the next request reads.
    ?assertMatch(#{ok := true,text := <<"Signed out.",_/binary>>},R(Login#{<<"action">> => <<"status">>,<<"key">> => Saved})),
    %% Cancel while the app has the browser open frees the assistant.
    #{attempt := _}=R(Login),
    Ref=erlang:monitor(process,ba_assistant),
    ?assertMatch(#{ok := true},R(#{<<"action">> => <<"cancel">>})),
    receive {'DOWN',Ref,process,_,killed} -> ok after 1000 -> error(not_cancelled) end,
    ?assertMatch(#{ok := true},R(Login#{<<"action">> => <<"status">>})).

%% Native hosts reach the assistant through the bridge; replies keep request_id.
bridge_test() ->
    Reply=json:decode(ba_bridge:request(json:encode(#{method => assistant,provider => other,request_id => <<"r1">>}))),
    ?assertMatch(#{<<"request_id">> := <<"r1">>,<<"ok">> := false,<<"text">> := <<"Unknown AI provider.">>},Reply).

%% A question with tool results is far longer than the iPhone socket's buffer.
long_request_test() ->
    {ok,Listen}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false}]),{ok,Port}=inet:port(Listen),
    {ok,App}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}]),
    {ok,S}=gen_tcp:accept(Listen),ok=inet:setopts(S,[{packet,line}]),
    Long=binary:copy(<<"a">>,500000),
    spawn_link(fun() -> ok=gen_tcp:send(App,[Long,"\nnext\n"]) end),
    {ok,Line}=ba_ios:read_line(S,[]),?assertEqual(<<Long/binary,"\n">>,iolist_to_binary(Line)),
    {ok,Next}=ba_ios:read_line(S,[]),?assertEqual(<<"next\n">>,iolist_to_binary(Next)),
    [gen_tcp:close(X) || X <- [S,App,Listen]].

%% Cancel ends the request holding the lock, so the next one can start.
cancel_test() ->
    Parent=self(),
    {Busy,Ref}=spawn_monitor(fun() ->
        true=register(ba_assistant,self()),
        Parent ! {ready,self()},
        receive stop -> ok end
    end),
    try
        receive {ready,Busy} -> ok after 1000 -> error(not_registered) end,
        ?assertMatch(#{ok := true,text := <<"Cancelled.">>},ba_assistant:request(#{<<"action">> => <<"cancel">>})),
        receive {'DOWN',Ref,process,Busy,killed} -> ok after 1000 -> error(not_cancelled) end,
        ?assertEqual(undefined,whereis(ba_assistant))
    after Busy ! stop end.
