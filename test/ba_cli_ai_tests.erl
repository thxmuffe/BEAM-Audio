-module(ba_cli_ai_tests).
-include_lib("eunit/include/eunit.hrl").

parse(Args) ->
    {ok,A,_,_}=argparse:parse(ba_cli_grammar:normalize(Args),ba_cli:spec("."),#{progname => "beamaudio"}),
    unicode:characters_to_binary(lists:join(" ",maps:get(words,A))).

login_test() ->
    [begin
        Result=ba_cli_ai:command(parse(Words),fun() -> error(unexpected_device) end,fun(X) -> X end),
        ?assertEqual(#{<<"provider">> => <<"chatgpt">>,<<"action">> => <<"login">>,<<"argument">> => <<>>},Result)
    end || Words <- [["ai","login"],["ai","login chatgpt"],["ai","login","chatgpt"],["/ai","login"]]],
    ?assertMatch(#{ok := false},ba_cli_ai:command(<<"/ai login secret">>,undefined,undefined)).

private_question_test() ->
    Text=parse(["ai","What happened to the iPhone speaker?","--devicename","CLI"]),
    ?assertEqual(<<"What happened to the iPhone speaker?">>,Text),
    Calls=[#{<<"name">> => <<"device">>,<<"arguments">> => #{<<"method">> => M,<<"params">> => P}}
           || {M,P} <- [{<<"snapshot">>,#{}},{<<"send">>,#{}},
                        {<<"inspect">>,#{<<"device">> => <<"phone">>,<<"log">> => <<"runtime.log">>}}]],
    Parent=self(),
    Device=fun(#{<<"method">> := <<"assistant_tool">>,<<"call">> :=
                 #{<<"owner">> := false,<<"arguments">> := #{<<"method">> := Method,<<"params">> := Params}}}) ->
        Parent ! {read,Method},
        Data=case {Method,Params} of
            {<<"snapshot">>,_} -> #{<<"devices">> => [<<"iPhone">>],<<"contacts">> => <<"SECRET">>,<<"messages">> => <<"SECRET">>};
            {<<"inspect">>,#{<<"offset">> := 808,<<"version">> := <<"v">>}} ->
                #{<<"data">> => base64:encode(<<"badmatch SECRET">>)};
            {<<"inspect">>,_} -> #{<<"size">> => 9000,<<"version">> => <<"v">>,<<"eof">> => false}
        end,
        #{<<"result">> => #{<<"ok">> => true,<<"result">> => Data}}
    end,
    Provider=fun
        (#{<<"turns">> := [#{<<"content">> := Q}],<<"spec">> := Spec}) ->
            ?assertEqual(Text,Q),
            ?assertEqual(nomatch,binary:match(iolist_to_binary(json:encode(Spec)),<<"wait_for_chat">>)),
            #{ok => true,tools => Calls};
        (#{<<"turns">> := [_,_,#{<<"content">> := Results}]}) ->
            [?assertNotEqual(nomatch,binary:match(Results,B)) || B <- [<<"iPhone">>,<<"badmatch">>]],
            ?assertEqual(nomatch,binary:match(Results,<<"SECRET">>)),
            #{ok => true,text => <<"Done">>,tools => []}
    end,
    ?assertMatch(#{ok := true},ba_cli_ai:command(Text,fun() -> Device end,Provider)),
    ?assertEqual([<<"snapshot">>,<<"inspect">>,<<"inspect">>],
                 [M || {read,M} <- element(2,process_info(self(),messages))]).
