%% ChatGPT plan access for every host. The host owns protected storage and browser.
%% Access/refresh tokens never reach the page, Device API, command line or Session.
-module(ba_chatgpt).
-export([run/2]).
-ifdef(TEST).
-export([run/3,callback/3,identity/4,grant/2,payload/4,completed/2]).
-endif.
-include_lib("public_key/include/public_key.hrl").
-define(ISSUER,<<"https://auth.openai.com">>).
-define(API,<<"https://api.openai.com/v1">>).
-define(SCOPE,<<"chatgpt.tokens.use.direct">>).

run(Request,Host) -> run(Request,Host,fun http/4).

run(#{<<"action">> := <<"cancel">>}=Request,_,_) -> ba_assistant:request(Request);
run(Request,Host,HTTP) ->
    try register(ba_assistant,self()) of
        true ->
            try
                #{load := Load}=Host,
                SavedState=case Load() of
                    undefined -> #{<<"host">> => host_id(),<<"registrations">> => [],<<"selected">> => 1};
                    Saved -> json:decode(Saved)
                end,
                State=host_state(SavedState),
                Result=action(maps:get(<<"action">>,Request,<<>>),maps:get(<<"argument">>,Request,<<>>),
                              {maps:get(<<"turns">>,Request,[]),ba_assistant:spec(Request)},State,Host,HTTP),
                case Result of
                    {tools,Calls} -> #{ok => true,text => <<>>,tools => Calls};
                    Text -> #{ok => true,text => Text,tools => []}
                end
            catch
                throw:{ai,Text2} -> #{ok => false,text => Text2,tools => []};
                error:credential_manager -> #{ok => false,text => <<"Could not access the protected AI login.">>,tools => []};
                _:_ -> #{ok => false,text => <<"ChatGPT request failed. Check your connection and /ai status.">>,tools => []}
            after unregister(ba_assistant)
            end
    catch error:badarg -> #{ok => false,text => <<"Another AI request is in progress.">>,tools => []}
    end.

action(<<"status">>,_,_,S,_,_) ->
    case maps:get(<<"grant">>,S,undefined) of
        undefined -> iolist_to_binary(["Signed out. Use /ai login. Saved accounts: ",integer_to_binary(length(registrations(S))),"."]);
        G ->
            Enabled=case permitted(G) of true -> <<"Uses your ChatGPT plan.">>;false -> <<"Plan usage disabled. Use /ai login to enable it.">> end,
            iolist_to_binary(["ChatGPT account ",integer_to_binary(maps:get(<<"selected">>,S))," · ",
                              maps:get(<<"model">>,S,<<"default model">>)," · ",Enabled])
    end;
action(<<"login">>,Arg,_,S,Host,HTTP) ->
    not (maps:is_key(<<"grant">>,S) andalso Arg=/=<<>>) orelse stop(<<"Use /ai logout before changing accounts.">>),
    N=length(registrations(S)),
    Index=case Arg of
        <<>> -> maps:get(<<"selected">>,S);
        <<"add">> -> N+1;
        _ -> try binary_to_integer(Arg) of I when I>0,I=<N -> I;_ -> bad_account() catch error:_ -> bad_account() end
    end,
    save(S,Host), %% Persist the stable host before opening authorization.
    Prior=case Index=<N of true -> lists:nth(Index,registrations(S));false -> #{} end,
    Attempt=#{state => random(),nonce => random(),verifier => random(),client => maps:get(<<"client">>,Prior,undefined)},
    {Client,Tokens}=login(S,Prior,Attempt,Host,HTTP),
    G=grant(Tokens,#{}),
    Metadata=discovery(HTTP),
    Keys=call(HTTP,get,maps:get(<<"jwks_uri">>,Metadata),[],undefined),
    Subject=identity(maps:get(<<"identity">>,G),Client,maps:get(nonce,Attempt),Keys),
    case Prior of
        #{<<"subject">> := Subject} -> ok;
        #{<<"subject">> := _} -> invalid();
        _ -> not lists:any(fun(R) -> maps:get(<<"client">>,R)=:=Client end,registrations(S)) orelse invalid()
    end,
    Rs=case Index=<N of true -> registrations(S);false -> registrations(S)++[#{<<"client">> => Client,<<"subject">> => Subject}] end,
    Next=(maps:remove(<<"model">>,S))#{<<"registrations">> := Rs,<<"selected">> := Index,<<"grant">> => G},
    save(Next,Host),
    case permitted(G) of
        true -> iolist_to_binary(["Signed in to ChatGPT account ",integer_to_binary(Index),". /ai questions use your ChatGPT plan."]);
        false -> <<"Signed in. ChatGPT plan usage was not enabled. Use /ai login to enable it.">>
    end;
action(<<"logout">>,_,_,S,Host,HTTP) ->
    Revoked=revoke(S,HTTP,2),
    save(maps:without([<<"grant">>,<<"model">>],S),Host),
    case Revoked of true -> <<"Signed out.">>;
        false -> <<"Signed out locally. Revocation unconfirmed. Disconnect ",(ba_assistant:name())/binary," in ChatGPT Settings.">> end;
action(Action,Arg,Turns,S,Host,HTTP) when Action=:=<<"model">>;Action=:=<<"ask">>;Action=:=<<"summarize">> ->
    {Token,Next}=access(S,Host,HTTP),
    #{<<"models">> := Catalog}=call(HTTP,get,<<?API/binary,"/models">>,auth(Token),undefined),
    Models=[M || #{<<"visibility">> := <<"list">>,<<"slug">> := Slug,<<"display_name">> := Name}=M <- Catalog,
                 is_binary(Slug),is_binary(Name)],
    Models=/=[] orelse stop(<<"No models available for this ChatGPT account.">>),
    Selected=case {Action,Arg} of
        {<<"model">>,Id} when Id=/=<<>> ->
            lists:any(fun(M) -> maps:get(<<"slug">>,M)=:=Id end,Models) orelse stop(<<"Unknown model. Use /ai models.">>),
            save(Next#{<<"model">> => Id},Host),Id;
        _ -> maps:get(<<"model">>,Next,undefined)
    end,
    Model=case [M || #{<<"slug">> := Id}=M <- Models,Id=:=Selected] of [M] -> M;[] -> hd(Models) end,
    Slug=maps:get(<<"slug">>,Model),
    case Action of
        <<"model">> -> iolist_to_binary(lists:join(<<"\n">>,
            [[case Id=:=Slug of true -> <<"✓ "/utf8>>;false -> <<>> end,Name," (",Id,")"]
             || #{<<"slug">> := Id,<<"display_name">> := Name} <- Models]));
        _ ->
            {Messages,Spec}=Turns,
            Body=payload(Slug,Messages,Spec,Action=:=<<"ask">>),
            Raw=checked(HTTP(post,<<?API/binary,"/responses">>,[{"accept","text/event-stream"}|auth(Token)],{json,Body})),
            completed(Raw,Spec)
    end;
action(_,_,_,_,_,_) -> stop(<<"Unknown AI command.">>).

bad_account() -> stop(<<"Use /ai login, /ai login <account number> or /ai login add.">>).
registrations(S) -> maps:get(<<"registrations">>,S).
registration(S) -> lists:nth(maps:get(<<"selected">>,S),registrations(S)).
save(S,#{store := Store}) -> Store(iolist_to_binary(json:encode(S))).
random() -> base64:encode(crypto:strong_rand_bytes(32),#{mode => urlsafe,padding => false}).
%% OpenAI accepts identifier URIs, not the bare random values used for PKCE.
%% Upgrade the old host field once; retain its account mappings and tokens.
host_state(#{<<"host">> := <<"urn:uuid:",_/binary>>}=S) -> S;
host_state(#{<<"host">> := <<"urn:ietf:params:oauth:jwk-thumbprint:",_/binary>>}=S) -> S;
host_state(#{<<"host">> := <<"did:key:",_/binary>>}=S) -> S;
host_state(S) -> S#{<<"host">> => host_id()}.
host_id() ->
    <<A:48,_:4,B:12,_:2,C:62>>=crypto:strong_rand_bytes(16),
    Hex=string:lowercase(binary:encode_hex(<<A:48,4:4,B:12,2:2,C:62>>)),
    <<H1:8/binary,H2:4/binary,H3:4/binary,H4:4/binary,H5:12/binary>>=Hex,
    <<"urn:uuid:",H1/binary,"-",H2/binary,"-",H3/binary,"-",H4/binary,"-",H5/binary>>.
stop(Text) -> throw({ai,Text}).
invalid() -> stop(<<"Could not verify the ChatGPT sign-in. Try /ai login again.">>).
auth(Token) -> [{"authorization","Bearer "++binary_to_list(Token)}].

login(S,Prior,A,#{open := Open},HTTP) ->
    {ok,Listen}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false},{packet,raw}]),
    try
        {ok,Port}=inet:port(Listen),
        Redirect=iolist_to_binary(["http://127.0.0.1:",integer_to_binary(Port),"/auth/callback"]),
        Client=maps:get(client,A),
        Fields=#{<<"client_id">> => case Client of undefined -> <<"dynamic_agent_client">>;_ -> Client end,
                 <<"ext_agent_host_id">> => maps:get(<<"host">>,S),<<"redirect_uri">> => Redirect,<<"response_type">> => <<"code">>,
                 <<"resource">> => ?API,<<"scope">> => <<"openid profile email offline_access resource.invoke chatgpt.tokens.use.direct">>,
                 <<"nonce">> => maps:get(nonce,A),<<"state">> => maps:get(state,A),<<"code_challenge_method">> => <<"S256">>,
                 <<"code_challenge">> => base64:encode(crypto:hash(sha256,maps:get(verifier,A)),#{mode => urlsafe,padding => false})},
        Extra=case Client of undefined -> #{<<"agent_name_hint">> => ba_assistant:name()};
            _ -> maps:with([<<"id_token_hint">>],case maps:get(<<"grant">>,S,undefined) of
                    #{<<"identity">> := Hint} -> #{<<"id_token_hint">> => Hint};_ -> Prior end) end,
        URL=iolist_to_binary([?ISSUER,"/api/accounts/authorize?",uri_string:compose_query(maps:to_list(maps:merge(Fields,Extra)))]),
        try Open(URL) catch _:_ -> stop(<<"Could not open the sign-in browser.">>) end,
        {Issued,Code}=accept(Listen,Port,A,erlang:monotonic_time(millisecond)+180000),
        Tokens=tokens(HTTP,#{<<"grant_type">> => <<"authorization_code">>,<<"client_id">> => Issued,
                            <<"code">> => Code,<<"code_verifier">> => maps:get(verifier,A),<<"redirect_uri">> => Redirect}),
        {Issued,Tokens}
    after gen_tcp:close(Listen) end.

accept(Listen,Port,A,Deadline) ->
    Left=Deadline-erlang:monotonic_time(millisecond),
    Left>0 orelse stop(<<"Sign-in timed out. Try /ai login again.">>),
    case gen_tcp:accept(Listen,Left) of
        {ok,Socket} ->
            Result=try callback(read(Socket,<<>>,min(Deadline,erlang:monotonic_time(millisecond)+8000)),Port,A)
                   catch throw:{ai,_}=Error -> Error;_:_ -> ignore end,
            Status=case Result of {ok,_,_} -> "200 OK";_ -> "400 Bad Request" end,
            gen_tcp:send(Socket,["HTTP/1.1 ",Status,"\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nReturn to ",ba_assistant:name()," to check sign-in."]),
            gen_tcp:close(Socket),
            case Result of {ok,Client,Code} -> {Client,Code};{ai,_}=E -> throw(E);ignore -> accept(Listen,Port,A,Deadline) end;
        _ -> stop(<<"Sign-in timed out. Try /ai login again.">>)
    end.
read(Socket,Acc,Deadline) when byte_size(Acc)=<16384 ->
    case binary:match(Acc,<<"\r\n\r\n">>) of
        nomatch ->
            Left=Deadline-erlang:monotonic_time(millisecond),true=Left>0,
            {ok,More}=gen_tcp:recv(Socket,0,Left),read(Socket,<<Acc/binary,More/binary>>,Deadline);
        _ -> Acc
    end.

callback(Request,Port,#{state := State,client := Client}) ->
    [Line|Headers]=binary:split(Request,<<"\r\n">>,[global]),
    Host=iolist_to_binary(["host: 127.0.0.1:",integer_to_binary(Port)]),
    case binary:split(Line,<<" ">>,[global]) of
        [<<"GET">>,<<"/auth/callback?",Query/binary>>,_] ->
            case [string:lowercase(H) || H <- Headers,string:prefix(string:lowercase(H),<<"host:">>)=/=nomatch] of
                [Host] ->
                    Q=uri_string:dissect_query(Query),
                    Get=fun(K) -> [V || {K2,V} <- Q,K2=:=K] end,
                    case Get(<<"state">>) of
                        [State] ->
                            Get(<<"error">>)=:=[] orelse stop(<<"Sign-in was declined or cancelled.">>),
                            Issued=case Get(<<"client_id">>) of [] when Client=/=undefined -> Client;[Id] -> Id;_ -> invalid() end,
                            is_binary(Issued) andalso Issued=/=<<>> andalso Issued=/=<<"dynamic_agent_client">> orelse invalid(),
                            (Client=:=undefined orelse Client=:=Issued) orelse invalid(),
                            case Get(<<"code">>) of [Code] when is_binary(Code),Code=/=<<>> -> {ok,Issued,Code};_ -> invalid() end;
                        _ -> ignore
                    end;
                _ -> ignore
            end;
        _ -> ignore
    end.

identity(Token,Client,Nonce,#{<<"keys">> := Keys}) ->
    [H,P,Sig]=binary:split(Token,<<".">>,[global]),
    #{<<"alg">> := <<"RS256">>,<<"kid">> := Kid}=json:decode(unbase(H)),
    [Key]=[K || #{<<"kid">> := Id,<<"kty">> := <<"RSA">>}=K <- Keys,Id=:=Kid,
               maps:get(<<"alg">>,K,<<"RS256">>)=:=<<"RS256">>,maps:get(<<"use">>,K,<<"sig">>)=:=<<"sig">>],
    Public=#'RSAPublicKey'{modulus=binary:decode_unsigned(unbase(maps:get(<<"n">>,Key))),
                           publicExponent=binary:decode_unsigned(unbase(maps:get(<<"e">>,Key)))},
    public_key:verify(<<H/binary,".",P/binary>>,sha256,unbase(Sig),Public) orelse invalid(),
    Claims=json:decode(unbase(P)),
    Aud=case maps:get(<<"aud">>,Claims) of A when is_binary(A) -> [A];A when is_list(A) -> A end,
    Exp=maps:get(<<"exp">>,Claims),
    maps:get(<<"iss">>,Claims)=:=?ISSUER andalso lists:member(Client,Aud) andalso
        maps:get(<<"azp">>,Claims,case Aud of [Client] -> Client;_ -> undefined end)=:=Client andalso
        maps:get(<<"nonce">>,Claims)=:=Nonce andalso is_number(Exp) andalso Exp>erlang:system_time(second) orelse invalid(),
    Subject=maps:get(<<"sub">>,Claims),is_binary(Subject) andalso Subject=/=<<>> orelse invalid(),Subject.
unbase(B) -> base64:decode(B,#{mode => urlsafe,padding => false}).

grant(T,Old) ->
    Access=maps:get(<<"access_token">>,T),Refresh=maps:get(<<"refresh_token">>,T,maps:get(<<"refresh">>,Old,undefined)),
    Identity=maps:get(<<"identity">>,Old,maps:get(<<"id_token">>,T,undefined)),Expires=maps:get(<<"expires_in">>,T),
    Scope=maps:get(<<"scope">>,T,maps:get(<<"scope">>,Old,<<>>)),
    lists:all(fun(B) -> is_binary(B) andalso B=/=<<>> end,[Access,Refresh,Identity]) andalso
        is_number(Expires) andalso Expires>0 andalso is_binary(Scope) orelse invalid(),
    #{<<"access">> => Access,<<"refresh">> => Refresh,<<"identity">> => Identity,<<"scope">> => Scope,
      <<"expires">> => erlang:system_time(second)+Expires}.
permitted(G) -> lists:member(?SCOPE,binary:split(maps:get(<<"scope">>,G),<<" ">>,[global])).
access(S,Host,HTTP) ->
    G=case maps:get(<<"grant">>,S,undefined) of undefined -> stop(<<"Sign in again with /ai login.">>);V -> V end,
    permitted(G) orelse stop(<<"ChatGPT plan usage was not enabled. Use /ai login to enable it.">>),
    case maps:get(<<"expires">>,G)>erlang:system_time(second)+90 of
        true -> {maps:get(<<"access">>,G),S};
        false ->
            Tokens=tokens(HTTP,#{<<"grant_type">> => <<"refresh_token">>,<<"client_id">> => maps:get(<<"client">>,registration(S)),
                                 <<"refresh_token">> => maps:get(<<"refresh">>,G)}),
            Fresh=grant(Tokens,G),Next=S#{<<"grant">> := Fresh},save(Next,Host),
            permitted(Fresh) orelse stop(<<"ChatGPT plan usage was not enabled. Use /ai login to enable it.">>),
            {maps:get(<<"access">>,Fresh),Next}
    end.
tokens(HTTP,Fields) -> call(HTTP,post,<<?ISSUER/binary,"/api/accounts/oauth/token">>,[],{form,Fields#{<<"resource">> => ?API}}).
discovery(HTTP) ->
    D=call(HTTP,get,<<?ISSUER/binary,"/.well-known/openid-configuration">>,[],undefined),
    maps:get(<<"issuer">>,D)=:=?ISSUER andalso trusted(maps:get(<<"jwks_uri">>,D)) orelse invalid(),D.
trusted(URL) ->
    case uri_string:parse(URL) of #{scheme := <<"https">>,host := <<"auth.openai.com">>}=U ->
        not maps:is_key(userinfo,U) andalso maps:get(port,U,443)=:=443;_ -> false end.
revoke(S,HTTP,Retries) ->
    case maps:get(<<"grant">>,S,undefined) of
        undefined -> true;
        G ->
            try
                D=discovery(HTTP),URL=maps:get(<<"revocation_endpoint">>,D),true=trusted(URL),
                {200,_}=HTTP(post,URL,[],{form,#{<<"client_id">> => maps:get(<<"client">>,registration(S)),
                    <<"token">> => maps:get(<<"refresh">>,G),<<"token_type_hint">> => <<"refresh_token">>}}),true
            catch _:_ when Retries>1 -> timer:sleep(1000),revoke(S,HTTP,Retries-1);_:_ -> false end
    end.

payload(Model,Turns,Spec,Tools) ->
    B=#{<<"model">> => Model,<<"input">> => ba_assistant:messages(Turns),<<"instructions">> => maps:get(instructions,Spec),
        <<"store">> => false,<<"stream">> => true},
    case Tools andalso maps:get(tools,Spec)=/=[] of true -> B#{<<"tools">> => ba_assistant:response_tools(Spec)};false -> B end.
completed(Body,Spec) -> events(binary:split(binary:replace(Body,<<"\r\n">>,<<"\n">>,[global]),<<"\n\n">>,[global]),Spec).
events([],_) -> stop(<<"ChatGPT disconnected before finishing the answer.">>);
events([Event|Rest],Spec) ->
    Lines=[string:trim(D,leading) || <<"data:",D/binary>> <- binary:split(Event,<<"\n">>,[global])],
    case Lines of
        [] -> events(Rest,Spec);
        _ ->
            case json:decode(iolist_to_binary(lists:join(<<"\n">>,Lines))) of
                #{<<"type">> := <<"response.completed">>,<<"response">> := #{<<"output">> := Output}} -> output(Output,Spec);
                #{<<"type">> := T} when T=:=<<"error">>;T=:=<<"response.failed">>;T=:=<<"response.incomplete">> ->
                    stop(<<"ChatGPT could not complete the answer. Check your plan and /ai status.">>);
                _ -> events(Rest,Spec)
            end
    end.
output(Items,Spec) ->
    Calls=[{N,A} || #{<<"type">> := <<"function_call">>,<<"name">> := N,<<"arguments">> := A} <- Items],
    case Calls of
        [] ->
            Parts=[Text || #{<<"type">> := <<"message">>,<<"content">> := Content} <- Items,Part <- Content,
                          Text <- [case Part of #{<<"type">> := <<"output_text">>,<<"text">> := V} -> V;
                                              #{<<"type">> := <<"refusal">>,<<"refusal">> := V} -> V;_ -> <<>> end],is_binary(Text),Text=/=<<>>],
            Parts=/=[] orelse stop(<<"ChatGPT returned no answer.">>),iolist_to_binary(lists:join(<<"\n">>,Parts));
        _ -> {tools,ba_assistant:tools(Calls,Spec)}
    end.

call(HTTP,Method,URL,Headers,Body) -> json:decode(checked(HTTP(Method,URL,Headers,Body))).
checked({200,Body}) -> Body;
checked({Code,Body}) ->
    Invalid=try json:decode(Body) of #{<<"error">> := <<"invalid_grant">>} -> true;_ -> false catch _:_ -> false end,
    stop(case {Code,Invalid} of
        {401,_} -> <<"Sign in again with /ai login.">>;
        {_,true} -> <<"Sign in again with /ai login.">>;
        {403,_} -> <<"ChatGPT plan access is unavailable. Check your permissions.">>;
        {429,_} -> <<"ChatGPT usage limit reached. Try later or check your plan.">>;
        _ -> <<"ChatGPT could not complete the request.">>
    end).
http(Method,URL,Headers,Body) ->
    {ok,_}=application:ensure_all_started([inets,ssl]),
    case inets:start(httpc,[{profile,?MODULE}]) of {ok,_} -> ok;{error,{already_started,_}} -> ok end,
    Spec=case Body of
        undefined -> {binary_to_list(URL),Headers};
        {form,F} -> {binary_to_list(URL),Headers,"application/x-www-form-urlencoded",uri_string:compose_query(maps:to_list(F))};
        {json,B} -> {binary_to_list(URL),Headers,"application/json",iolist_to_binary(json:encode(B))}
    end,
    ba_assistant:resolve(maps:get(host,uri_string:parse(URL))),
    Timeout=case URL=:=<<?API/binary,"/responses">> of true -> 120000;false -> 15000 end,
    {ok,{{_,Status,_},_,Reply}}=httpc:request(Method,Spec,[{timeout,Timeout},{connect_timeout,15000},
        {autoredirect,false},{ssl,ba_assistant:tls()}],[{body_format,binary}],?MODULE),
    {Status,Reply}.
