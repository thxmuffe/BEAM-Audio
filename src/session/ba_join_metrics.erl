%% A graph can be reduced again, including overlapping graphs. Keep each
%% observation once and count the latest state of each attempt once.
-module(ba_join_metrics).
-export([graph/1,from_reports/2]).

from_reports(Session,Devices) ->
    graph([#{<<"device">> => Id,<<"session">> => Session,<<"attempt">> => Attempt,
             <<"started_ms">> => Start,<<"at_ms">> => At,<<"elapsed_ms">> => Elapsed,
             <<"seq">> => Seq,<<"target">> => Target,<<"count">> => N,
             <<"half_ms">> => value(<<"join_half_ms">>,M),<<"full_ms">> => value(<<"join_full_ms">>,M)}
           || {Id,#{<<"audio_measurements">> := M}} <- maps:to_list(Devices),
              #{<<"join_target">> := [#{<<"at_ms">> := Start,<<"value">> := Target}],
                <<"join_neighbours">> := [#{<<"at_ms">> := At,<<"value">> := N}],
                <<"join_attempt">> := [#{<<"value">> := Attempt}],
                <<"join_seq">> := [#{<<"value">> := Seq}],
                <<"join_elapsed_ms">> := [#{<<"value">> := Elapsed}]} <- [M]]).

value(Key,M) ->
    case maps:get(Key,M,[]) of [#{<<"value">> := V}] -> V;_ -> null end.

graph(Items) ->
    Unique=lists:foldl(fun add/2,#{},Items),
    Rows=[R || {_,R} <- lists:sort(maps:to_list(Unique))],
    Latest=maps:values(maps:from_list([{key(R),R} || R <- Rows])),
    AtTarget=length([ok || #{<<"count">> := N,<<"target">> := T} <- Latest,N>=T]),
    #{<<"observations">> => Rows,
      <<"summary">> => #{<<"attempts">> => length(Latest),<<"at_target">> => AtTarget,
          <<"half_ms">> => timing(<<"half_ms">>,Latest),<<"full_ms">> => timing(<<"full_ms">>,Latest)}}.

add(#{<<"observations">> := Rows},Acc) -> lists:foldl(fun add/2,Acc,Rows);
add(#{<<"seq">> := Seq}=R,Acc) ->
    K={key(R),Seq},
    %% History carries the event name as well as the graph's timing fields.
    Acc#{K => maps:merge(maps:get(K,Acc,#{}),R)}.

key(#{<<"session">> := Session,<<"device">> := Device,<<"started_ms">> := Start,<<"attempt">> := Attempt}) ->
    {Session,Device,Start,Attempt}.

timing(Key,Rows) ->
    Values=[V || R <- Rows,V <- [maps:get(Key,R)],is_integer(V)],
    Count=length(Values),Total=lists:sum(Values),
    #{<<"count">> => Count,<<"sum">> => Total,<<"missing">> => length(Rows)-Count,
      <<"mean">> => case Count of 0 -> null;_ -> Total/Count end,
      <<"max">> => case Values of [] -> null;_ -> lists:max(Values) end}.
