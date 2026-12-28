%% The private /ai assistant for every app host (Mac, iPhone, Windows):
%% ChatGPT (ba_chatgpt), OpenRouter and the local Ollama server. Hosts keep
%% only what is native to them: the saved provider key (Keychain, Credential
%% Manager) and opening the system browser. Nothing here returns a key, provider error body or account
%% detail to the page.
%%
%% Request (JSON object): provider, action, argument, turns, and from the host
%% `key` (the saved key or null) and, after a browser sign-in, `attempt`.
%% Reply: ok, text, tools, and host instructions:
%%   store  - save this key;    forget - delete the saved key;
%%   open   - open this URL in the system browser;
%%   attempt - after doing the above, send the same request again with this
%%   attempt to go on (after open, it waits for the sign-in to finish).
%% run/2 does this for a host written in Erlang.
-module(ba_assistant).
-export([request/1,run/2,name/0,messages/1,spec/1,tools/2,chat_tools/1,response_tools/1,tls/0,resolve/1]).
-ifdef(TEST).
-export([callback/3,challenge/1]).
-endif.

-define(OPENROUTER,"https://openrouter.ai/api/v1/").
-define(OLLAMA,"http://127.0.0.1:11434/v1/").
-define(LOGIN_SECONDS,180).
-define(HOST_SECONDS,60).  %% for an app to save a login or open the browser
%% The page sends what the assistant may do (spec: instructions and tools,
%% from ba_assistant_tools on this Device) with every question; replies name
%% the tool calls the model asked for, with their arguments, for the page to run.
-define(MAX_CALLS,4).

%% For a host written in Erlang. Host: load() -> Key | undefined,
%% store(Key | undefined), open(URL). Returns only what the page may see.
run(#{<<"provider">> := <<"chatgpt">>}=Request,Host) -> ba_chatgpt:run(Request,Host);
run(Request,#{load := Load,store := Store,open := Open}) ->
    %% Only the page's own fields; the key and attempt come from this host.
    Base=(maps:with([<<"provider">>,<<"action">>,<<"argument">>,<<"turns">>,<<"spec">>],Request))#{
        <<"key">> => case Load() of undefined -> null;Key -> Key end},
    Reply=follow(request(Base),Store),
    Final=case Reply of
        #{open := URL,attempt := Attempt} ->
            try Open(URL) of _ -> follow(request(Base#{<<"attempt">> => Attempt}),Store)
            catch _:_ -> fail(<<"Could not open the sign-in browser.">>) end;
        _ -> Reply
    end,
    maps:with([ok,text,tools],Final).

follow(#{store := Key}=Reply,Store) -> Store(Key),Reply;
follow(#{forget := true}=Reply,Store) -> Store(undefined),Reply;
follow(Reply,_) -> Reply.

%% Cancel ends the request in progress and any sign-in waiting for the browser.
%% Its caller gets no reply; the page has already dropped it.
request(#{<<"action">> := <<"cancel">>}) ->
    [exit(Pid,kill) || Name <- [?MODULE,ba_assistant_login],Pid <- [whereis(Name)],is_pid(Pid),Pid=/=self()],
    #{ok => true,text => <<"Cancelled.">>,tools => []};
request(#{<<"provider">> := <<"chatgpt">>}=Request) -> chatgpt(Request);
%% One request at a time per Device: the registered name is the lock and is
%% released when the request process ends, however it ends.
request(Request) when is_map(Request) ->
    try register(?MODULE,self()) of
        true ->
            try provider(maps:get(<<"provider">>,Request,<<"chatgpt">>),Request)
            after unregister(?MODULE)
            end
    catch error:badarg -> fail(<<"Another AI request is in progress.">>)
    end;
request(_) -> fail(<<"Invalid AI request.">>).

%% ChatGPT for an app, which can only send requests. ba_chatgpt runs in a
%% process of its own, and what it asks of its host becomes a reply with an
%% attempt; the request that brings the attempt back lets it go on. So a
%% renewed login is saved before it is used, as with a host written in Erlang.
chatgpt(#{<<"attempt">> := Id}) when is_binary(Id) ->
    case whereis(?MODULE) of
        undefined -> fail(<<"The AI request ended. Try again.">>);
        Pid ->
            Ref=erlang:monitor(process,Pid),
            Pid ! {go_on,Id,self()},
            chatgpt_reply(Pid,Ref)
    end;
chatgpt(Request) ->
    App=self(),
    {Pid,Ref}=spawn_monitor(fun() ->
        put(app,App),
        Load=fun() -> case maps:get(<<"key">>,Request,null) of null -> undefined;Key -> Key end end,
        Reply=ba_chatgpt:run(Request,#{load => Load,store => fun(Key) -> ask_app(#{store => Key}) end,
                                       open => fun(URL) -> ask_app(#{open => URL}) end}),
        get(app) ! {self(),Reply}
    end),
    chatgpt_reply(Pid,Ref).

chatgpt_reply(Pid,Ref) ->
    receive
        {Pid,Reply} -> erlang:demonitor(Ref,[flush]),Reply;
        {'DOWN',Ref,process,Pid,_} -> fail(<<"The AI request ended. Try again.">>)
    end.

ask_app(Ask) ->
    Id=list_to_binary(random()),
    get(app) ! {self(),Ask#{ok => true,text => <<>>,tools => [],attempt => Id}},
    receive {go_on,Id,App} -> put(app,App),ok
    after ?HOST_SECONDS*1000 -> error(app_gone)
    end.

provider(Name,Request) when Name=:=<<"openrouter">>;Name=:=<<"ollama">> ->
    Provider=binary_to_atom(Name),
    Key=case maps:get(<<"key">>,Request,null) of K when is_binary(K),K=/=<<>> -> K;_ -> undefined end,
    try action(Provider,text(maps:get(<<"action">>,Request,<<>>)),text(maps:get(<<"argument">>,Request,<<>>)),
               Key,maps:get(<<"attempt">>,Request,null),{maps:get(<<"turns">>,Request,[]),spec(Request)}) of
        {tools,Calls} -> #{ok => true,text => <<>>,tools => Calls};
        Reply when is_map(Reply) -> maps:merge(#{ok => true,tools => []},Reply);
        Text -> #{ok => true,text => Text,tools => []}
    catch
        throw:{ai,Message} -> fail(Message);
        _:_ -> fail(case Provider of
            ollama -> <<"Check that Ollama is running on this Device at 127.0.0.1:11434.">>;
            openrouter -> <<"OpenRouter request failed. Check your connection and account.">>
        end)
    end;
provider(_,_) -> fail(<<"Unknown AI provider.">>).

fail(Text) -> #{ok => false,text => Text,tools => []}.
stop(Text) -> throw({ai,Text}).
text(Value) when is_binary(Value) -> Value;
text(_) -> <<>>.

action(Provider,<<"logout">>,_,_,_,_) ->
    model(Provider,undefined),
    case Provider of
        openrouter -> #{forget => true,text => <<"OpenRouter key removed locally. Revoke it in OpenRouter Settings.">>};
        ollama -> <<"Ollama model selection cleared.">>
    end;
action(Provider,Action,Argument,Key,Attempt,Turns) ->
    Remote=Provider=:=openrouter,
    Selected=model(Provider),
    if
        Action=:=<<"status">> ->
            State=case {Remote,Key} of {false,_} -> <<"Ollama on this Device">>;
                {true,undefined} -> <<"OpenRouter signed out">>;_ -> <<"OpenRouter key saved">> end,
            <<State/binary," · "/utf8,(case Selected of undefined -> <<"Choose a model with /ai models">>;_ -> Selected end)/binary>>;
        Remote andalso (Action=:=<<"login">> orelse Action=:=<<"initialize">>) -> connect(Action,Key,Attempt);
        Remote andalso Key=:=undefined -> stop(<<"Use /ai login openrouter first.">>);
        Action=:=<<"model">>;Action=:=<<"login">> -> choose(Provider,Key,Selected,Argument);
        Action=:=<<"ask">>;Action=:=<<"summarize">> ->
            Selected=:=undefined andalso stop(<<"Choose a model first with /ai models and /ai model <id>.">>),
            {Messages,Spec}=Turns,
            ask(Provider,Key,Selected,Messages,Spec,Action=:=<<"ask">>);
        true -> stop(<<"Unknown AI command.">>)
    end.

%% OpenRouter: sign in only without a saved key. The first call starts the
%% sign-in and asks the host to open the browser; the second waits for it.
connect(Action,Key,Attempt) ->
    Done=fun(Extra) ->
        maps:merge(Extra,case Action of
            <<"initialize">> -> model(openrouter,<<"openrouter/free">>),#{text => <<"OpenRouter Free ready.">>};
            _ -> #{text => <<"OpenRouter connected. Use /ai models and /ai model <id>. Usage may cost credits.">>}
        end)
    end,
    case {Key,Attempt} of
        {undefined,null} -> {URL,Id}=login_begin(),#{open => URL,attempt => Id,text => <<"Continue with openrouter in your browser…"/utf8>>};
        {undefined,Id} when is_binary(Id) -> Done(#{store => login_wait(Id)});
        {undefined,_} -> stop(<<"Invalid sign-in attempt.">>);
        _ -> Done(#{})
    end.

choose(Provider,Key,Selected,Argument) ->
    #{<<"data">> := Data}=call(Provider,"models",Key,undefined),
    Ids=[Id || #{<<"id">> := Id} <- Data,is_binary(Id)],
    Ids=:=[] andalso stop(<<"No models available. Install a model in Ollama or check provider access.">>),
    case Argument of
        <<>> ->
            Lines=[case Id of Selected -> <<"✓ "/utf8,Id/binary>>;_ -> Id end || Id <- Ids],
            iolist_to_binary(lists:join(<<"\n">>,[<<"Choose with /ai model <id>">>|Lines]));
        _ ->
            lists:member(Argument,Ids) orelse stop(<<"Unknown model. Use /ai models.">>),
            model(Provider,Argument),
            <<"Selected ",Argument/binary>>
    end.

ask(Provider,Key,Model,Turns,Spec,WithTools) ->
    Body0=#{<<"model">> => Model,<<"stream">> => false,
            <<"messages">> => [#{<<"role">> => <<"system">>,<<"content">> => maps:get(instructions,Spec)}|messages(Turns)]},
    Body=case WithTools andalso maps:get(tools,Spec)=/=[] of
        true -> Body0#{<<"tools">> => chat_tools(Spec)};
        false -> Body0
    end,
    Message=case call(Provider,"chat/completions",Key,Body) of
        #{<<"choices">> := [#{<<"message">> := M}|_]} when is_map(M) -> M;
        _ -> stop(<<"No answer returned.">>)
    end,
    case maps:get(<<"tool_calls">>,Message,null) of
        Calls when is_list(Calls),Calls=/=[] ->
            {tools,tools([{N,A} || #{<<"function">> := #{<<"name">> := N,<<"arguments">> := A}} <- Calls],Spec)};
        _ ->
            case maps:get(<<"content">>,Message,null) of
                Text when is_binary(Text),Text=/=<<>> -> Text;
                _ -> stop(<<"No answer returned.">>)
            end
    end.

%% What the page may let the assistant do: instructions and tools, each tool a
%% name, a description and a JSON schema for its arguments.
spec(#{<<"spec">> := #{<<"instructions">> := I,<<"tools">> := Tools}})
        when is_binary(I),byte_size(I)=<65536,is_list(Tools),length(Tools)=<16 ->
    #{instructions => I,tools => [case T of
        #{<<"name">> := N,<<"description">> := D,<<"schema">> := S} when is_binary(N),is_binary(D),is_map(S) ->
            #{name => N,description => D,schema => S};
        _ -> stop(<<"Invalid AI tool list.">>)
     end || T <- Tools]};
spec(_) -> #{instructions => <<"You help with ",(name())/binary,", a shared audio Session. Keep answers short.">>,tools => []}.

%% What sign-in pages and the model call this program. A product sets its own.
name() -> swarm_settings:app(assistant_name,<<"BEAM Audio">>).

chat_tools(#{tools := Tools}) ->
    [#{<<"type">> => <<"function">>,<<"function">> => #{<<"name">> => N,<<"description">> => D,<<"parameters">> => S}}
     || #{name := N,description := D,schema := S} <- Tools].
response_tools(#{tools := Tools}) ->
    [#{<<"type">> => <<"function">>,<<"name">> => N,<<"description">> => D,<<"parameters">> => S}
     || #{name := N,description := D,schema := S} <- Tools].

%% The model's tool calls, {Name, Arguments as JSON text}: only the spec's
%% tools, each with an object of arguments. The page runs them; the Device
%% checks each one again (ba_assistant_tools).
tools(Calls,#{tools := Tools}) ->
    (Calls=/=[] andalso length(Calls)=<?MAX_CALLS) orelse stop(<<"Invalid tool request.">>),
    Known=[N || #{name := N} <- Tools],
    [case lists:member(Name,Known) andalso (try json:decode(Args) catch _:_ -> false end) of
        Map when is_map(Map) -> #{<<"name">> => Name,<<"arguments">> => Map};
        _ -> stop(<<"Unsupported tool request. Nothing executed.">>)
     end || {Name,Args} <- Calls,is_binary(Name),is_binary(Args)].

%% Earlier exchanges, the question, and each tool step's calls and results.
messages(Turns) when is_list(Turns),Turns=/=[],length(Turns)=<40 ->
    case lists:last(Turns) of
        #{<<"role">> := <<"user">>} -> ok;
        _ -> stop(<<"Invalid or oversized AI message.">>)
    end,
    [case Turn of
        #{<<"role">> := Role,<<"content">> := Content}
          when (Role=:=<<"user">> orelse Role=:=<<"assistant">>),is_binary(Content),byte_size(Content)=<65536 ->
            #{<<"role">> => Role,<<"content">> => Content};
        _ -> stop(<<"Invalid or oversized AI message.">>)
     end || Turn <- Turns];
messages(_) -> stop(<<"Invalid or oversized AI message.">>).

%% HTTP: verified TLS, no redirects, a profile of its own. The iPhone resolves
%% names and trusts roots as the Reception connection does there.
call(Provider,Path,Key,Body) ->
    {ok,_}=application:ensure_all_started([inets,ssl]),
    case inets:start(httpc,[{profile,?MODULE}]) of {ok,_} -> ok;{error,{already_started,_}} -> ok end,
    Provider=:=openrouter andalso resolve(<<"openrouter.ai">>),
    URL=case Provider of ollama -> ?OLLAMA;openrouter -> ?OPENROUTER end++Path,
    Auth=case Key of undefined -> [];_ -> [{"authorization","Bearer "++binary_to_list(Key)}] end,
    {Method,Spec}=case Body of
        undefined -> {get,{URL,Auth}};
        _ -> {post,{URL,Auth,"application/json",iolist_to_binary(json:encode(Body))}}
    end,
    case httpc:request(Method,Spec,[{timeout,120000},{connect_timeout,15000},{autoredirect,false},{ssl,tls()}],
                       [{body_format,binary}],?MODULE) of
        {ok,{{_,200,_},_,Reply}} -> json:decode(Reply);
        {ok,{{_,401,_},_,_}} -> stop(<<"Check your provider login with /ai status.">>);
        {ok,{{_,402,_},_,_}} -> stop(<<"Insufficient provider credits. Choose another model with /ai model.">>);
        {ok,{{_,429,_},_,_}} -> stop(<<"Provider usage limit reached. Try later.">>);
        {ok,_} -> stop(<<"Request rejected. Check /ai models and provider permissions.">>);
        {error,Reason} -> erlang:error(Reason)
    end.

resolve(Host) ->
    case swarm_settings:app(reception_resolver) of
        {ok,{Module,Function}} -> {ok,_}=Module:Function(Host);
        undefined -> ok
    end.

tls() ->
    CA=case swarm_settings:app(reception_cacertfile) of
        {ok,File} -> [{cacertfile,File}];
        undefined -> [{cacerts,public_key:cacerts_get()}]
    end,
    [{verify,verify_peer},{depth,10},
     {customize_hostname_check,[{match_fun,public_key:pkix_verify_hostname_match_fun(https)}]}|CA].

%% OpenRouter PKCE with a one-time IPv4 loopback callback, owned by its own
%% process so it outlives the request that opened the browser. Only a request
%% to the attempt's random path finishes it; the code never reaches the page.
login_begin() ->
    Parent=self(),
    {Pid,Ref}=spawn_monitor(fun() -> login(Parent) end),
    receive
        {Pid,{ok,URL,Id}} -> erlang:demonitor(Ref,[flush]),{URL,Id};
        {'DOWN',Ref,process,Pid,_} -> stop(<<"Could not start the local sign-in callback.">>)
    after 5000 -> exit(Pid,kill),stop(<<"Could not start the local sign-in callback.">>)
    end.

login_wait(Id) ->
    Pid=whereis(ba_assistant_login),
    is_pid(Pid) orelse stop(<<"Sign-in timed out. Try /ai login again.">>),
    Ref=erlang:monitor(process,Pid),
    Pid ! {wait,self(),Ref,Id},
    receive
        {Ref,{ok,Key}} -> erlang:demonitor(Ref,[flush]),Key;
        {Ref,{error,Text}} -> erlang:demonitor(Ref,[flush]),stop(Text);
        {'DOWN',Ref,process,Pid,_} -> stop(<<"Sign-in timed out. Try /ai login again.">>)
    after (?LOGIN_SECONDS+30)*1000 -> stop(<<"Sign-in timed out. Try /ai login again.">>)
    end.

login(Parent) ->
    %% A newer sign-in replaces an unfinished one.
    case whereis(ba_assistant_login) of undefined -> ok;Old -> exit(Old,kill),timer:sleep(50) end,
    true=register(ba_assistant_login,self()),
    Deadline=erlang:monotonic_time(millisecond)+?LOGIN_SECONDS*1000,
    Verifier=random(),State=random(),Id=list_to_binary(random()),
    {ok,Listen}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false},{packet,raw}]),
    {ok,Port}=inet:port(Listen),
    Callback="http://127.0.0.1:"++integer_to_list(Port)++"/auth/callback/"++State,
    URL=list_to_binary("https://openrouter.ai/auth?"++uri_string:compose_query([{"callback_url",Callback},
        {"code_challenge",challenge(Verifier)},{"code_challenge_method","S256"}])),
    Parent ! {self(),{ok,URL,Id}},
    receive
        {wait,From,Ref,Id} ->
            Result=try
                Code=accept(Listen,Port,State,Deadline),
                Grant=#{<<"code">> => Code,<<"code_verifier">> => list_to_binary(Verifier),<<"code_challenge_method">> => <<"S256">>},
                case call(openrouter,"auth/keys",undefined,Grant) of
                    #{<<"key">> := Key} when is_binary(Key),Key=/=<<>> -> {ok,Key};
                    _ -> {error,<<"OpenRouter returned no key.">>}
                end
            catch throw:{ai,Text} -> {error,Text};
                  _:_ -> {error,<<"OpenRouter request failed. Check your connection and account.">>}
            end,
            From ! {Ref,Result};
        {wait,From,Ref,_} -> From ! {Ref,{error,<<"Invalid sign-in attempt.">>}}
    after ?LOGIN_SECONDS*1000 -> ok
    end,
    gen_tcp:close(Listen).

random() -> binary_to_list(base64:encode(crypto:strong_rand_bytes(32),#{mode => urlsafe,padding => false})).
challenge(Verifier) -> binary_to_list(base64:encode(crypto:hash(sha256,Verifier),#{mode => urlsafe,padding => false})).

accept(Listen,Port,State,Deadline) ->
    Left=Deadline-erlang:monotonic_time(millisecond),
    Left > 0 orelse stop(<<"Sign-in timed out. Try /ai login again.">>),
    case gen_tcp:accept(Listen,Left) of
        {ok,Socket} ->
            Result=try callback(read(Socket,<<>>),Port,State) catch throw:{ai,_}=E -> E;_:_ -> ignore end,
            Status=case Result of {ok,_} -> "200 OK";_ -> "400 Bad Request" end,
            gen_tcp:send(Socket,["HTTP/1.1 ",Status,"\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n"
                "Connection: close\r\n\r\nReturn to ",name()," to check sign-in."]),
            gen_tcp:close(Socket),
            case Result of
                {ok,Code} -> Code;
                {ai,_}=Failure -> throw(Failure);
                ignore -> accept(Listen,Port,State,Deadline)
            end;
        {error,timeout} -> stop(<<"Sign-in timed out. Try /ai login again.">>);
        {error,_} -> stop(<<"Could not start the local sign-in callback.">>)
    end.

read(Socket,Acc) when byte_size(Acc) =< 16384 ->
    case binary:match(Acc,<<"\r\n\r\n">>) of
        nomatch -> {ok,More}=gen_tcp:recv(Socket,0,8000),read(Socket,<<Acc/binary,More/binary>>);
        _ -> Acc
    end.

%% {ok,Code} for this attempt's callback; ignore for any unrelated request.
callback(Request,Port,State) ->
    [Line|Headers]=binary:split(Request,<<"\r\n">>,[global]),
    Host=list_to_binary("host: 127.0.0.1:"++integer_to_list(Port)),
    Path=list_to_binary("/auth/callback/"++State++"?"),
    case binary:split(Line,<<" ">>,[global]) of
        [<<"GET">>,Target,_] ->
            Matches=lists:member(Host,[string:lowercase(H) || H <- Headers]) andalso
                binary:longest_common_prefix([Target,Path])=:=byte_size(Path),
            case Matches of
                false -> ignore;
                true ->
                    Query=uri_string:dissect_query(binary:part(Target,byte_size(Path),byte_size(Target)-byte_size(Path))),
                    lists:keymember(<<"error">>,1,Query) andalso stop(<<"Sign-in was declined or cancelled.">>),
                    case [V || {<<"code">>,V} <- Query] of
                        [Code] when is_binary(Code),Code=/=<<>> -> {ok,Code};
                        _ -> stop(<<"Invalid OpenRouter callback.">>)
                    end
            end;
        _ -> ignore
    end.

%% Selected models, per provider, in the Device's state folder.
model(Provider) -> maps:get(atom_to_binary(Provider),models(),undefined).
model(Provider,Model) ->
    Models=case Model of undefined -> maps:remove(atom_to_binary(Provider),models());
        _ -> (models())#{atom_to_binary(Provider) => Model} end,
    ok=file:write_file(models_file(),json:encode(Models)).
models() ->
    case file:read_file(models_file()) of
        {ok,Bytes} -> try json:decode(Bytes) of M when is_map(M) -> M;_ -> #{} catch _:_ -> #{} end;
        _ -> #{}
    end.
models_file() ->
    Dir=swarm_settings:env("BA_STATE_DIR"),
    is_list(Dir) orelse stop(<<"The assistant needs the Device's state folder.">>),
    filename:join(Dir,"ai-models.json").
