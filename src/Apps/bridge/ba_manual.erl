%% Search the manuals built into this runtime. No checkout or network needed.
-module(ba_manual).
-behaviour(swarm_device_api).
-export([commands/0,command/2,search/1]).
-include("../../../builds/intermediates/manual.hrl").

commands() -> [
    {manual,window,read,<<"Search the installed source manuals. Returns paths, line numbers, usage, comments and signatures. All words match one line. Page by 16.">>,
        [{<<"query">>,<<"string">>,required,<<"Topic, module, filename or function, e.g. turn_servers or ba_response_policy.">>},
         {<<"project">>,<<"string">>,optional,<<"beam, avoin or all (default).">>},
         {<<"offset">>,<<"integer">>,optional,<<"Skip this many matches.">>}]}].
command(manual,R) -> search(R).

search(#{<<"query">> := Query}=R) when is_binary(Query),byte_size(Query)=<200 ->
    Offset=maps:get(<<"offset">>,R,0),
    Terms=string:lexemes(string:casefold(Query),": \t\n"),
    case {maps:get(<<"project">>,R,<<"all">>),is_integer(Offset) andalso Offset>=0 andalso Terms=/=[]} of
        {P,true} when P=:= <<"all">>;P=:= <<"beam">>;P=:= <<"avoin">> ->
            Books=[{<<"beam">>,?MANUAL}]++product(),
            Matches=[<<Name/binary," ",Line/binary>> || {Name,Book} <- Books,P=:= <<"all">> orelse P=:=Name,
                Line <- binary:split(zlib:gunzip(base64:decode(Book)),<<"\n">>,[global]),
                matches(string:casefold(Line),Terms)],
            Total=length(Matches),
            {ok,#{available => [N || {N,_} <- Books],total => Total,offset => Offset,
                  entries => lists:sublist(lists:nthtail(min(Offset,Total),Matches),16)}};
        _ -> {error,invalid_request}
    end;
search(_) -> {error,invalid_request}.

matches(Line,Terms) -> lists:all(fun(T) -> binary:match(Line,T)=/=nomatch end,Terms).

product() ->
    case code:ensure_loaded(ba_product_manual) of
        {module,M} -> [{<<"avoin">>,M:book()}];
        _ -> []
    end.
