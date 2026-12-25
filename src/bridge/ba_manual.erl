%% Search the manuals built into this runtime. No checkout or network needed.
-module(ba_manual).
-export([search/1]).
-include("../../builds/intermediates/manual.hrl").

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
