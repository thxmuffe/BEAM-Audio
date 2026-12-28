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

%% A product's name replaces the core's in what the model and sign-in pages read.
name_test() ->
    ?assertEqual(<<"BEAM Audio">>,ba_assistant:name()),
    ok=application:set_env(ba_device,assistant_name,<<"My Audio">>),
    try
        #{<<"instructions">> := I}=ba_assistant_tools:spec(),
        ?assertNotEqual(nomatch,binary:match(I,<<"one My Audio Device">>))
    after application:unset_env(ba_device,assistant_name) end.

private_question_test() ->
    Text=parse(["ai","What happened to the iPhone speaker?","--devicename","CLI"]),
    ?assertEqual(<<"What happened to the iPhone speaker?">>,Text),
    Calls=[#{<<"name">> => <<"device">>,<<"arguments">> => #{<<"method">> => M,<<"params">> => P}}
           || {M,P} <- [{<<"snapshot">>,#{}},{<<"offset">>,#{<<"offset_ms">> => 450}},
                        {<<"inspect">>,#{<<"device">> => <<"phone">>,<<"log">> => <<"runtime.log">>}}]],
    Parent=self(),
    Device=fun(#{<<"method">> := <<"assistant_tool">>,<<"call">> :=
                 #{<<"owner">> := Owner,<<"arguments">> := #{<<"method">> := Method,<<"params">> := Params}}}) ->
        Parent ! {read,Method,Owner},
        Data=case {Method,Params} of
            {<<"snapshot">>,_} -> #{<<"devices">> => [<<"iPhone">>],<<"contacts">> => <<"SECRET">>,<<"messages">> => <<"SECRET">>};
            {<<"offset">>,_} -> <<"done">>;
            {<<"inspect">>,_} -> #{<<"errors">> => [#{<<"reason">> => <<"badmatch">>}],<<"data">> => <<"SECRET">>}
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
    ?assertEqual([{<<"snapshot">>,true},{<<"offset">>,true},{<<"inspect">>,true}],
                 [{M,O} || {read,M,O} <- element(2,process_info(self(),messages))]).
