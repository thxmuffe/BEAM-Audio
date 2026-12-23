%% Private, single-turn diagnostics shared by beamaudio ai and the local Main page.
-module(ba_cli_ai).
-export([run/2,request/1]).
-ifdef(TEST).
-export([command/3]).
-endif.

run(Args,Root) ->
    Text=unicode:characters_to_binary(lists:join(" ",maps:get(words,Args,[]))),
    Device=fun() ->
        case ba_cli:list_origin(Args) of
            none -> none;
            Name -> fun(R) -> ba_cli:request(Name,R) end
        end
    end,
    Reply=command(Text,Device,fun(B) -> ba_cli_ai_host:request(Root,B) end),
    case {maps:get(json,Args,false),Reply} of
        {_,#{ok := false,text := Error}} -> throw({cli_error,1,#{error => Error}});
        {true,_} -> ba_cli:emit(Reply);
        {false,#{text := Answer}} -> io:put_chars([Answer,$\n])
    end.

%% Called solely through the token-protected, loopback-only /api/ai route.
request(Body) ->
    {ok,Root}=application:get_env(ba_device_web,ai_root),
    Provider=fun(B) -> ba_cli_ai_host:request(Root,B) end,
    case Body of
        #{<<"command">> := Text} when is_binary(Text) ->
            Scope=maps:with([<<"session">>],Body),
            Device=fun(R) ->
                Reply=ba_sessions:request(maps:merge(R,Scope)),
                json:decode(iolist_to_binary(json:encode(Reply)))
            end,
            command(Text,fun() -> Device end,Provider);
        _ -> Provider(Body)  %% AVOIN Chat already manages its own tool loop.
    end.

command(Text,Device,Provider) ->
    Input=case string:trim(Text) of
        <<"/ai">> -> <<>>;
        <<"/ai ",Rest/binary>> -> string:trim(Rest);
        Other -> Other
    end,
    case string:lexemes(Input," \t\n\r") of
        [] -> help();
        [<<"help">>] -> help();
        [<<"login">>] -> control(Provider,<<"login">>,<<>>);
        [<<"login">>,<<"chatgpt">>] -> control(Provider,<<"login">>,<<>>);
        [<<"login">>|_] -> failure(<<"Use /ai login chatgpt without passwords or tokens.">>);
        [A] when A=:=<<"status">>;A=:=<<"logout">> -> control(Provider,A,<<>>);
        [<<"models">>] -> control(Provider,<<"model">>,<<>>);
        [<<"model">>,Id] -> control(Provider,<<"model">>,Id);
        _ when byte_size(Input)>12000 -> failure(<<"Question too long.">>);
        _ ->
            case Device() of
                none -> failure(<<"No local Device. Start beamaudio ui and join a Session first.">>);
                Request ->
                    {Allowed,Spec}=ba_assistant_tools:diagnostics(),
                    ask(Provider,Request,Allowed,Spec,[turn(<<"user">>,Input)],8)
            end
    end.

help() -> #{ok => true,text => <<"Private ChatGPT: /ai login, /ai status, /ai models, /ai model ID, /ai logout or /ai QUESTION.">>}.
failure(Text) -> #{ok => false,text => Text}.
control(Provider,Action,Arg) ->
    Provider(#{<<"provider">> => <<"chatgpt">>,<<"action">> => Action,<<"argument">> => Arg}).
turn(Role,Content) -> #{<<"role">> => Role,<<"content">> => Content}.

ask(Provider,Request,Allowed,Spec,Turns,Left) ->
    Action=case Left of 0 -> <<"summarize">>;_ -> <<"ask">> end,
    case Provider(#{<<"provider">> => <<"chatgpt">>,<<"action">> => Action,
                    <<"spec">> => Spec,<<"turns">> => Turns}) of
        #{ok := true,tools := [_|_]=Calls} when Left>0 ->
            Results=[diagnose(Call,Allowed,Request) || Call <- Calls],
            Next=Turns++[turn(<<"assistant">>,bounded(<<"Tool calls: ">>,Calls)),
                         turn(<<"user">>,bounded(<<"Tool results: ">>,Results))],
            ask(Provider,Request,Allowed,Spec,Next,Left-1);
        #{tools := [_|_]} -> failure(<<"No answer after eight diagnostic steps.">>);
        Reply -> Reply
    end.

bounded(Prefix,Value) ->
    B=iolist_to_binary([Prefix,json:encode(Value)]),
    case byte_size(B)>48000 of
        false -> B;
        true -> <<Prefix/binary,"Too much data. Request fewer readings.">>
    end.

diagnose(#{<<"name">> := <<"device">>,<<"arguments">> := #{<<"method">> := M}=Args},Allowed,Request) ->
    Params=maps:get(<<"params">>,Args,#{}),
    try
        true=lists:member(M,Allowed) andalso is_map(Params),
        read(M,Params,Request)
    catch _:_ -> #{error => <<"Diagnostic unavailable or refused.">>} end;
diagnose(_,_,_) -> #{error => <<"Only Device diagnostics are available.">>}.

read(<<"inspect">>=M,#{<<"log">> := Log,<<"device">> := Id},Request) ->
    true=lists:member(Log,[<<"runtime.log">>,<<"runtime.log.0">>,<<"runtime.log.1">>,<<"runtime.log.2">>]),
    P=#{<<"device">> => Id,<<"log">> => Log},
    Chunk=case tool(M,P,Request) of
        #{<<"eof">> := false,<<"size">> := Size,<<"version">> := V} ->
            tool(M,P#{<<"offset">> => max(0,Size-ba_inspection:chunk_size()),<<"version">> => V},Request);
        First -> First
    end,
    %% Only known error tags leave the host, never log lines or arguments.
    LogBytes=base64:decode(maps:get(<<"data">>,Chunk)),
    Tags=[<<"badmatch">>,<<"badarg">>,<<"badkey">>,<<"case_clause">>,<<"function_clause">>,
          <<"noproc">>,<<"timeout">>,<<"underrun">>,<<"overrun">>,<<"device_unavailable">>],
    #{recent_error_tags => [Tag || Tag <- Tags,binary:match(LogBytes,Tag)=/=nomatch]};
read(<<"snapshot">>=M,P,Request) ->
    maps:with([<<"device">>,<<"device_name">>,<<"devices">>,<<"live">>,<<"audio">>,<<"clock">>],
              tool(M,P,Request));
read(M,P,Request) -> tool(M,P,Request).

tool(Method,Params,Request) ->
    Call=#{<<"name">> => <<"device">>,<<"owner">> => false,
           <<"arguments">> => #{<<"method">> => Method,<<"params">> => Params}},
    case Request(#{<<"method">> => <<"assistant_tool">>,<<"call">> => Call}) of
        #{<<"result">> := #{<<"ok">> := true,<<"result">> := Result}} -> Result;
        _ -> error(unavailable)
    end.
