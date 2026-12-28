%% Host bindings for the CLI and its local web window. Provider secrets stay
%% in the OS credential store. Only the helper's stdin/stdout carries them.
-module(ba_cli_ai_host).
-export([request/2]).

request(Root,Body) ->
    Provider=maps:get(<<"provider">>,Body,<<"chatgpt">>),
    case Provider of
        <<"ollama">> -> run(Body,fun() -> undefined end,fun(_) -> ok end);
        P when P=:=<<"chatgpt">>;P=:=<<"openrouter">> ->
            Secret=fun(Value) -> credential(Root,binary_to_list(P),Value) end,
            run(Body#{<<"provider">> => P},fun() -> Secret(get) end,Secret);
        _ -> #{ok => false,text => <<"Unknown provider.">>,tools => []}
    end.

run(Body,Load,Store) ->
    try ba_assistant:run(Body,#{load => Load,store => Store,open => fun browser/1})
    catch error:credential_manager ->
        #{ok => false,text => <<"Cannot access the OS credential store. See the BEAM Audio CLI setup.">>,tools => []}
    end.

browser(URL) ->
    {Exe,Args}=case os:type() of
        {unix,darwin} -> {"/usr/bin/open",[]};
        {win32,_} -> {filename:join([os:getenv("SystemRoot"),"System32","rundll32.exe"]),["url.dll,FileProtocolHandler"]};
        _ -> {os:find_executable("xdg-open"),[]}
    end,
    _=open_port({spawn_executable,Exe},[exit_status,hide,{env,swarm_native_env:without_secrets()},
        {args,Args++[binary_to_list(URL)]}]),ok.

credential(Root,Provider,Value) ->
    {Op,Input}=case Value of
        get -> {"get",none};
        undefined -> {"delete",none};
        _ -> {"set",base64:encode(Value)}
    end,
    {Exe,Args}=case os:type() of
        {unix,darwin} -> {filename:join([Root,"builds","Apps","CLI","ba_keychain"]),[]};
        _ ->
            Python=case os:type() of {win32,_} -> "python";_ -> "python3" end,
            {os:find_executable(Python),[filename:join([Root,"src/Apps/assistant","credentials.py"])]}
    end,
    try
        Port=open_port({spawn_executable,Exe},[binary,exit_status,use_stdio,hide,
            {env,swarm_native_env:without_secrets()},
            {args,Args++[Op,Provider]}]),
        Input=:=none orelse port_command(Port,[Input,$\n]),
        case {Op,collect(Port,<<>>)} of
            {"get",{0,B}} when B=/=<<>> -> base64:decode(B);
            {"get",{2,<<>>}} -> undefined;
            {Action,{0,<<>>}} when Action=/="get" -> ok;
            _ -> error(credential_manager)
        end
    catch _:_ -> error(credential_manager) end.

collect(Port,Acc) ->
    receive
        {Port,{data,Bytes}} -> collect(Port,<<Acc/binary,Bytes/binary>>);
        {Port,{exit_status,Status}} -> {Status,Acc}
    after 30000 -> port_close(Port),error(credential_manager)
    end.
