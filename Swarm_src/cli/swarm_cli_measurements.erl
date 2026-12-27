%% Measurement commands and network rates; the Device owns measurements and approval decisions.
-module(swarm_cli_measurements).
-export([run/1,refresh_rates/3]).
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
    All=maps:get(all_pages,A,false),
    All andalso Action=/=<<"read">> andalso fail(<<"Use --all-pages with measure read.">>),
    emit(swarm_cli:session_source(A),Request,All).

%% Keep the Device reply bound and cursor semantics. Pin subsequent pages
%% to the first run even if a different recording starts during export.
emit(Device,Request,All) ->
    #{<<"result">> := Page}=swarm_cli:request(Device,Request),
    case {All,Page} of
        {true,#{<<"run">> := #{<<"state">> := <<"recording">>}}} ->
            fail(<<"Stop the measurement run before exporting all pages.">>);
        {true,#{<<"run">> := #{<<"id">> := Run},<<"eof">> := false,<<"next">> := Next}} ->
            Next>maps:get(<<"after">>,Request) orelse fail(<<"Measurement cursor did not advance.">>),
            swarm_cli:emit(Page),
            emit(Device,Request#{<<"run">> => Run,<<"after">> := Next},true);
        _ -> swarm_cli:emit(Page)
    end.

fail(Text) -> throw({cli_error,2,#{error => Text}}).

%% Count all new receipts between terminal refreshes, including bursts that
%% finished before this look. Use elapsed time rather than assuming exactly 1 s.
refresh_rates(Frames,Previous,Now) ->
    lists:mapfoldl(fun(Frame,Acc) ->
        Key={maps:get(<<"device">>,Frame,undefined),maps:get(<<"session">>,maps:get(<<"session">>,Frame,#{}),undefined)},
        case maps:find(<<"gossip_stats">>,Frame) of
            {ok,#{<<"received">> := Total}=Stats} ->
                Next=case maps:find(Key,Previous) of
                    {ok,{Old,At}} when Now>At,Total>=Old ->
                        Frame#{<<"gossip_stats">> := Stats#{<<"per_second">> => round((Total-Old)*1000/(Now-At)),
                            <<"since_refresh">> => Total-Old,<<"refresh_ms">> => Now-At}};
                    _ -> Frame
                end,
                {Next,Acc#{Key => {Total,Now}}};
            _ -> {Frame,Acc}
        end
    end,#{},Frames).
