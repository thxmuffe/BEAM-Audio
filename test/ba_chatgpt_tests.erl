-module(ba_chatgpt_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").
-define(USER,#{<<"role">> => <<"user">>,<<"content">> => <<"hello">>}).

callback_test() ->
    A=#{state => <<"state">>,client => undefined},
    Req=fun(Q) -> <<"GET /auth/callback?",Q/binary," HTTP/1.1\r\nHost: 127.0.0.1:5000\r\n\r\n">> end,
    Good= <<"state=state&code=code&client_id=issued">>,
    ?assertEqual({ok,<<"issued">>,<<"code">>},ba_chatgpt:callback(Req(Good),5000,A)),
    ?assertEqual(ignore,ba_chatgpt:callback(Req(Good),5001,A)),
    ?assertEqual(ignore,ba_chatgpt:callback(Req(<<"state=other&error=access_denied">>),5000,A)),
    ?assertThrow({ai,_},ba_chatgpt:callback(Req(<<"state=state&error=access_denied">>),5000,A)),
    [?assertException(throw,{ai,_},ba_chatgpt:callback(Req(Q),5000,A)) || Q <-
        [<<"state=state&code=a">>,<<"state=state&code=a&code=b&client_id=issued">>,
         <<"state=state&code=a&client_id=dynamic_agent_client">>]],
    ?assertEqual({ok,<<"issued">>,<<"code">>},ba_chatgpt:callback(Req(<<"state=state&code=code">>),5000,A#{client := <<"issued">>})),
    ?assertThrow({ai,_},ba_chatgpt:callback(Req(Good),5000,A#{client := <<"other">>})).

spec() -> ba_assistant:spec(#{<<"spec">> => ba_assistant_tools:spec()}).
payload_test() ->
    Body=ba_chatgpt:payload(<<"model">>,[?USER],spec(),true),
    ?assertMatch(#{<<"model">> := <<"model">>,<<"store">> := false,<<"stream">> := true},Body),
    ?assertMatch([#{<<"type">> := <<"function">>,<<"name">> := <<"device">>},#{<<"name">> := <<"wait_for_chat">>}],maps:get(<<"tools">>,Body)),
    ?assertNot(maps:is_key(<<"tools">>,ba_chatgpt:payload(<<"model">>,[?USER],spec(),false))),
    ?assertThrow({ai,_},ba_chatgpt:payload(<<"model">>,[#{<<"role">> => <<"system">>,<<"content">> => <<"x">>}],spec(),false)).

event(Output) -> iolist_to_binary(["data: ",json:encode(#{<<"type">> => <<"response.completed">>,<<"response">> => #{<<"output">> => Output}}),"\r\n\r\n"]).
message() -> #{<<"type">> => <<"message">>,<<"content">> => [#{<<"type">> => <<"output_text">>,<<"text">> => <<"hello">>}]}.
stream_test() ->
    S=spec(),
    ?assertEqual(<<"hello">>,ba_chatgpt:completed(<<": keepalive\r\n\r\n",(event([message()]))/binary>>,S)),
    Tool=#{<<"type">> => <<"function_call">>,<<"name">> => <<"wait_for_chat">>,<<"arguments">> => <<"{\"seconds\":5}">>},
    ?assertEqual({tools,[#{<<"name">> => <<"wait_for_chat">>,<<"arguments">> => #{<<"seconds">> => 5}}]},ba_chatgpt:completed(event([Tool]),S)),
    ?assertThrow({ai,_},ba_chatgpt:completed(event([Tool#{<<"name">> := <<"shell">>}]),S)),
    ?assertThrow({ai,_},ba_chatgpt:completed(<<"data: {\"type\":\"response.failed\"}\n\n">>,S)),
    ?assertThrow({ai,_},ba_chatgpt:completed(<<"data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n">>,S)).

grant_test() ->
    Old=ba_chatgpt:grant(#{<<"access_token">> => <<"a">>,<<"refresh_token">> => <<"r">>,
        <<"id_token">> => <<"id">>,<<"scope">> => <<"chatgpt.tokens.use.direct">>,<<"expires_in">> => 3600},#{}),
    Fresh=ba_chatgpt:grant(#{<<"access_token">> => <<"b">>,<<"refresh_token">> => <<"new">>,
        <<"id_token">> => <<"replacement-hint">>,<<"expires_in">> => 1800},Old),
    ?assertMatch(#{<<"access">> := <<"b">>,<<"refresh">> := <<"new">>,<<"identity">> := <<"id">>,<<"scope">> := <<"chatgpt.tokens.use.direct">>},Fresh),
    ?assertThrow({ai,_},ba_chatgpt:grant(#{<<"access_token">> => <<"a">>,<<"expires_in">> => 3600},#{})).

b64(B) -> base64:encode(B,#{mode => urlsafe,padding => false}).
keys(Private) -> #{<<"keys">> => [#{<<"kid">> => <<"test">>,<<"kty">> => <<"RSA">>,
    <<"n">> => b64(binary:encode_unsigned(Private#'RSAPrivateKey'.modulus)),
    <<"e">> => b64(binary:encode_unsigned(Private#'RSAPrivateKey'.publicExponent))}]}.
claims(Nonce) -> #{<<"iss">> => <<"https://auth.openai.com">>,<<"aud">> => <<"issued">>,<<"nonce">> => Nonce,
                  <<"exp">> => erlang:system_time(second)+3600,<<"sub">> => <<"subject">>}.
token(Private,Claims) ->
    H=b64(iolist_to_binary(json:encode(#{<<"alg">> => <<"RS256">>,<<"kid">> => <<"test">>}))),
    P=b64(iolist_to_binary(json:encode(Claims))),Signed= <<H/binary,".",P/binary>>,
    <<Signed/binary,".",(b64(public_key:sign(Signed,sha256,Private)))/binary>>.

identity_test_() -> {timeout,30,fun() ->
    Private=public_key:generate_key({rsa,2048,65537}),Keys=keys(Private),C=claims(<<"nonce">>),
    ?assertEqual(<<"subject">>,ba_chatgpt:identity(token(Private,C),<<"issued">>,<<"nonce">>,Keys)),
    [begin
        T=token(Private,maps:merge(C,Change)),
        ?assertThrow({ai,_},ba_chatgpt:identity(T,<<"issued">>,<<"nonce">>,Keys))
     end || Change <- [#{<<"iss">> => <<"https://other.invalid">>},#{<<"aud">> => <<"other">>},
         #{<<"nonce">> => <<"other">>},#{<<"exp">> => 1},#{<<"exp">> => <<"future">>},#{<<"azp">> => <<"other">>}]]
end}.

cancel_login_test() ->
    Self=self(),Host=#{load => fun() -> undefined end,store => fun(_) -> ok end,
        open => fun(URL) -> Self ! {opened,URL},ok end},
    HTTP=fun(_,_,_,_) -> error(unexpected_network_request) end,
    {Pid,Ref}=spawn_monitor(fun() -> ba_chatgpt:run(#{<<"action">> => <<"login">>},Host,HTTP) end),
    URL=receive {opened,U} -> U after 2000 -> error(no_browser) end,
    ?assertMatch(#{ok := true},ba_chatgpt:run(#{<<"action">> => <<"cancel">>},Host,HTTP)),
    receive {'DOWN',Ref,process,Pid,killed} -> ok after 2000 -> error(not_cancelled) end,
    #{query := Q}=uri_string:parse(URL),
    Fields=maps:from_list(uri_string:dissect_query(Q)),
    #{port := Port}=uri_string:parse(maps:get(<<"redirect_uri">>,Fields)),
    ?assertMatch({error,_},gen_tcp:connect({127,0,0,1},Port,[binary],1000)),
    ?assertEqual(undefined,whereis(ba_assistant)).

session_test_() -> {timeout,30,fun session/0}.

host_identifier_migration_test() ->
    Pattern= <<"^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$">>,
    Registration=#{<<"client">> => <<"issued">>,<<"subject">> => <<"subject">>},
    Legacy=#{<<"host">> => <<"old-bare-random-value">>,<<"registrations">> => [Registration],<<"selected">> => 1},
    try
        [begin
            put(saved_host,Initial),
            Host=#{load => fun() -> get(saved_host) end,store => fun(B) -> put(saved_host,B),ok end,
                   open => fun(URL) ->
                       #{query := Q}=uri_string:parse(URL),
                       F=maps:from_list(uri_string:dissect_query(Q)),
                       put(opened_host,maps:get(<<"ext_agent_host_id">>,F)),error(test_browser_cancel)
                   end},
            Run=fun() -> ba_chatgpt:run(#{<<"action">> => <<"login">>},Host,
                                       fun(_,_,_,_) -> error(unexpected_network) end) end,
            ?assertMatch(#{ok := false},Run()),
            Id=get(opened_host),?assertMatch({match,_},re:run(Id,Pattern)),
            Saved=json:decode(get(saved_host)),?assertEqual(Id,maps:get(<<"host">>,Saved)),
            Expected=case Initial of undefined -> [];_ -> [Registration] end,
            ?assertEqual(Expected,maps:get(<<"registrations">>,Saved)),
            ?assertMatch(#{ok := false},Run()),?assertEqual(Id,get(opened_host))
        end || Initial <- [undefined,iolist_to_binary(json:encode(Legacy))]]
    after erase(saved_host),erase(opened_host) end.

session() ->
    Private=public_key:generate_key({rsa,2048,65537}),
    put(saved,undefined),put(refresh,false),put(deny,false),put(requests,[]),
    Host=#{load => fun() -> get(saved) end,store => fun(S) -> put(saved,S),ok end,
           open => fun open/1},
    HTTP=fun(Method,URL,Headers,Body) ->
        put(requests,[{Method,URL,Headers,Body}|get(requests)]),
        Data=case URL of
            <<"https://auth.openai.com/api/accounts/oauth/token">> ->
                {form,F}=Body,?assertEqual(<<"https://api.openai.com/v1">>,maps:get(<<"resource">>,F)),
                ?assertEqual(<<"issued">>,maps:get(<<"client_id">>,F)),
                case maps:get(<<"grant_type">>,F) of
                    <<"refresh_token">> ->
                        put(refresh,true),?assertEqual(<<"refresh">>,maps:get(<<"refresh_token">>,F)),
                        ?assertNot(maps:is_key(<<"scope">>,F)),
                        #{<<"access_token">> => <<"fresh">>,<<"refresh_token">> => <<"rotated">>,<<"expires_in">> => 3600};
                    _ ->
                        Params=get(authorize),Verifier=maps:get(<<"code_verifier">>,F),
                        ?assertEqual(b64(crypto:hash(sha256,Verifier)),maps:get(<<"code_challenge">>,Params)),
                        ?assertEqual(maps:get(<<"redirect_uri">>,Params),maps:get(<<"redirect_uri">>,F)),
                        #{<<"access_token">> => <<"access">>,<<"refresh_token">> => <<"refresh">>,<<"expires_in">> => 3600,
                          <<"id_token">> => token(Private,claims(maps:get(<<"nonce">>,Params))),<<"scope">> => <<"chatgpt.tokens.use.direct">>}
                end;
            <<"https://auth.openai.com/.well-known/openid-configuration">> ->
                #{<<"issuer">> => <<"https://auth.openai.com">>,<<"jwks_uri">> => <<"https://auth.openai.com/keys">>,
                  <<"revocation_endpoint">> => <<"https://auth.openai.com/revoke">>};
            <<"https://auth.openai.com/keys">> -> keys(Private);
            <<"https://auth.openai.com/revoke">> ->
                {form,#{<<"token">> := <<"rotated">>,<<"client_id">> := <<"issued">>}}=Body,empty;
            <<"https://api.openai.com/v1/models">> ->
                #{<<"models">> => [#{<<"slug">> => <<"model">>,<<"display_name">> => <<"Model">>,<<"visibility">> => <<"list">>}]};
            <<"https://api.openai.com/v1/responses">> ->
                ?assert(lists:member({"authorization","Bearer fresh"},Headers)),
                {json,#{<<"store">> := false,<<"stream">> := true,<<"input">> := Input}}=Body,
                ?assertEqual([?USER],Input),
                {raw,event([message()])}
        end,
        case Data of empty -> {200,<<>>};{raw,B} -> {200,B};_ -> {200,iolist_to_binary(json:encode(Data))} end
    end,
    Run=fun(Action,Arg) -> ba_chatgpt:run(#{<<"action">> => Action,<<"argument">> => Arg,<<"turns">> => [?USER],<<"key">> => <<"page-supplied">>},Host,HTTP) end,
    ?assertMatch(#{ok := true,text := <<"Signed out.",_/binary>>},Run(<<"status">>,<<>>)),
    ?assertMatch(#{ok := true},Run(<<"login">>,<<>>)),
    Original=json:decode(get(saved)),HostId=maps:get(<<"host">>,Original),
    ?assertMatch(<<"urn:uuid:",_/binary>>,HostId),
    ?assertEqual(<<"dynamic_agent_client">>,maps:get(<<"client_id">>,get(authorize))),
    ?assertNot(maps:is_key(store,Run(<<"status">>,<<>>))),
    G=maps:get(<<"grant">>,Original),put(saved,iolist_to_binary(json:encode(Original#{<<"grant">> := G#{<<"expires">> := 0}}))),
    ?assertMatch(#{ok := true,text := <<"hello">>,tools := []},Run(<<"ask">>,<<>>)),
    ?assertEqual(true,get(refresh)),
    ?assertEqual(<<"rotated">>,maps:get(<<"refresh">>,maps:get(<<"grant">>,json:decode(get(saved))))),
    ?assertMatch(#{ok := true},Run(<<"model">>,<<"model">>)),
    ?assertMatch(#{ok := false},Run(<<"model">>,<<"other">>)),
    %% A failed new authorization must leave the active account intact.
    Before=get(saved),put(deny,true),?assertMatch(#{ok := false},Run(<<"login">>,<<>>)),
    ?assertEqual(Before,get(saved)),
    ?assertEqual(<<"issued">>,maps:get(<<"client_id">>,get(authorize))),
    ?assertNot(maps:is_key(<<"agent_name_hint">>,get(authorize))),
    ?assertMatch(#{ok := true,text := <<"Signed out.">>},Run(<<"logout">>,<<>>)),
    Final=json:decode(get(saved)),?assertNot(maps:is_key(<<"grant">>,Final)),
    ?assertEqual(HostId,maps:get(<<"host">>,Final)),?assertEqual(1,length(maps:get(<<"registrations">>,Final))),
    ?assertMatch(#{ok := false},Run(<<"ask">>,<<>>)),
    %% No token exchange or inference without the granted permission.
    put(saved,iolist_to_binary(json:encode(Original#{<<"grant">> := G#{<<"scope">> := <<"openid">>}}))),
    Requests=get(requests),?assertMatch(#{ok := false},Run(<<"ask">>,<<>>)),?assertEqual(Requests,get(requests)),
    [erase(K) || K <- [saved,refresh,deny,requests,authorize]].

open(URL) ->
    #{scheme := <<"https">>,host := <<"auth.openai.com">>,path := <<"/api/accounts/authorize">>,query := Q}=uri_string:parse(URL),
    Params=maps:from_list(uri_string:dissect_query(Q)),put(authorize,Params),
    ?assertNotEqual(undefined,get(saved)),
    #{port := Port,path := Path}=uri_string:parse(maps:get(<<"redirect_uri">>,Params)),
    Tail=case get(deny) of true -> <<"&error=access_denied">>;_ -> <<"&code=code&client_id=issued">> end,
    {ok,S}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],2000),
    ok=gen_tcp:send(S,["GET ",Path,"?state=",maps:get(<<"state">>,Params),Tail,
                      " HTTP/1.1\r\nHost: 127.0.0.1:",integer_to_binary(Port),"\r\n\r\n"]),
    %% The callback accepts after this function returns; do not wait here.
    gen_tcp:close(S),ok.
