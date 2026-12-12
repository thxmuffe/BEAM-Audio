%% CLI arguments only; the Device owns measurements and approval decisions.
-module(ba_cli_measurements).
-export([run/1]).
run(A) ->
    Actions=[B || {K,B} <- [{start,<<"start">>},{stop,<<"stop">>},{read,<<"read">>},{record,<<"record">>}],maps:get(K,A,false)],
    Action=case Actions of [] -> <<"status">>;[Only] -> Only;_ -> fail(<<"Choose one of --start, --stop, --read or --record.">>) end,
    Base=#{<<"method">> => <<"measurements">>,<<"action">> => Action},
    Request=case Action of
        <<"start">> -> Base#{<<"interval_ms">> => maps:get(interval,A),
                            <<"sources">> => [unicode:characters_to_binary(N) || N <- string:lexemes(maps:get(sources,A),",")]};
        <<"read">> -> maps:merge(Base,(maps:from_list([{<<"run">>,unicode:characters_to_binary(R)} || R <- [maps:get(run,A,undefined)],R=/=undefined]))#{
            <<"after">> => maps:get('after',A),<<"limit">> => maps:get(limit,A)});
        <<"record">> ->
            case {maps:find(name,A),maps:find(value,A)} of
                {{ok,Name},{ok,Value}} ->
                    Parsed=try json:decode(unicode:characters_to_binary(Value)) catch _:_ -> fail(<<"--value must be JSON.">>) end,
                    Base#{<<"name">> => unicode:characters_to_binary(Name),<<"value">> => Parsed};
                _ -> fail(<<"--record needs --name and --value JSON.">>)
            end;
        _ -> Base
    end,
    Reply=ba_cli:request(ba_cli:session_source(A),Request),
    ba_cli:emit(maps:get(<<"result">>,Reply)).
fail(Text) -> throw({cli_error,2,#{error => Text}}).
