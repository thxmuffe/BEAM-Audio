%% Only AI reads use this projection. Ordinary Inspect downloads are unchanged.
-module(swarm_assistant_log).
-export([read/2]).

read(#{<<"log">> := Name}=Params,Read) ->
    case lists:member(Name,[<<"runtime.log">>,<<"runtime.log.0">>,<<"runtime.log.1">>,<<"runtime.log.2">>]) of
        false -> {error,<<"unsupported_log">>};
        true ->
            case Read(Params) of
                {ok,#{<<"eof">> := false,<<"size">> := Size,<<"version">> := V}}
                        when not is_map_key(<<"offset">>,Params) ->
                    Limit=swarm_inspection:chunk_size(),
                    summary(Read(Params#{<<"offset">> => max(0,Size-Limit),<<"length">> => Limit,<<"version">> => V}));
                Result -> summary(Result)
            end
    end.

summary({error,_}=Error) -> Error;
summary({ok,#{<<"data">> := Encoded}=Chunk}) ->
    Bytes=base64:decode(Encoded),
    Reports=re:split(Bytes,<<"^=|(?=^[0-9]{4}-[0-9]{2}-[0-9]{2}T)">>,[multiline]),
    Errors=[E || Report <- Reports,E <- report(Report)],
    Network=[#{<<"reason">> => Reason,<<"count">> => Count} ||
        Reason <- [<<"invalid_turn_server">>, <<"unsupported_turn_uri">>, <<"ICE server DNS lookup failed">>],
        Count <- [length(binary:matches(Bytes,Reason))], Count>0],
    Summary=#{<<"errors">> => Network ++ lists:nthtail(max(0,length(Errors)-4),Errors)},
    Start=maps:get(<<"next">>,Chunk,0)-byte_size(Bytes),
    case Start>0 of
        true -> {ok,Summary#{<<"previous_offset">> => max(0,Start-swarm_inspection:chunk_size())}};
        false -> {ok,Summary}
    end.

%% Never return process arguments, log lines or exception values.
report(Report) ->
    Pattern = <<"\\b(badmatch|badarg|badkey|badmap|case_clause|function_clause|if_clause|badarith|"
                "undef|noproc|timeout|underrun|overrun|device_unavailable)\\b">>,
    case re:run(Report,Pattern,[{capture,[1],binary}]) of
        nomatch -> [];
        {match,[Reason]} ->
            Error=#{<<"reason">> => Reason,<<"frames">> => frames(Report)},
            case re:run(Report,<<"\\b(?:ba|swarm|avoin)_[a-z0-9_]{1,80}\\b">>,[{capture,first,binary}]) of
                nomatch -> [Error];
                {match,[Module]} -> [Error#{<<"module">> => Module}]
            end
    end.

frames(Report) ->
    Pattern = <<"\\b((?:ba|swarm|avoin)_[a-z0-9_]{1,80}\\.erl)[\"}]?}?[,:\\s]+(?:[{]line,\\s*|line\\s+)?([0-9]{1,6})\\b">>,
    case re:run(Report,Pattern,[global,{capture,[1,2],binary}]) of
        nomatch -> [];
        {match,Matches} -> [<<File/binary,":",Line/binary>> || [File,Line] <- lists:sublist(Matches,6)]
    end.
