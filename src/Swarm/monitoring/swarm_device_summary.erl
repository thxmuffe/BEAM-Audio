%% Network fields shared by local diagnostics and the application summary.
-module(swarm_device_summary).
-export([latest_join/0,current/1,events/2]).
-ifdef(TEST).
-export([joining/1]).
-endif.

current(#{<<"neighbours">> := Neighbours}=Row) ->
    #{<<"neighbours">> => length(Neighbours),
      <<"build">> => maps:get(<<"version">>,maps:get(<<"build">>,Row,#{}),null)}.

latest_join() ->
    Scope=swarm_session_scope:current(),
    case events(fun(B) -> swarm_join_history:page(Scope,B) end,fun(_) -> true end) of
        {error,_} -> null;
        {Rows,_} -> joining(Rows)
    end.

%% The newest attempt to join, also when it began before the range.
joining([]) -> null;
joining([#{<<"attempt">> := Attempt}=Last|_]=Rows) ->
    Seen=lists:reverse(lists:takewhile(fun(#{<<"attempt">> := A}) -> A=:=Attempt end,Rows)),
    First=case lists:splitwith(fun(#{<<"count">> := N}) -> N=:=0 end,Seen) of
        {[_|_],[#{<<"elapsed_ms">> := Ms}|_]} -> Ms;
        _ -> null
    end,
    (maps:with([<<"target">>,<<"half_ms">>,<<"full_ms">>,<<"started_ms">>],Last))#{<<"first_neighbour_ms">> => First}.

%% Newest first, until Wanted ends or the history does: {Rows,Rolled}.
events(Page,Wanted) -> events(Page,Wanted,swarm_json:max_count(),[]).
events(Page,Wanted,Before,Acc) ->
    case Page(Before) of
        {ok,#{<<"events">> := Rows,<<"more">> := More,<<"rolled">> := Rolled}} ->
            Fit=lists:takewhile(Wanted,Rows),
            case More andalso length(Fit)=:=length(Rows) of
                true -> events(Page,Wanted,maps:get(<<"seq">>,lists:last(Rows)),[Fit|Acc]);
                %% Rolled only matters if the range reached the oldest row.
                false -> {lists:append(lists:reverse([Fit|Acc])),Rolled andalso length(Fit)=:=length(Rows)}
            end;
        Error -> Error
    end.
