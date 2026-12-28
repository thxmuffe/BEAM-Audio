%% A graph can be reduced again, including overlapping graphs. Keep each
%% observation once and count the latest state of each attempt once.
-module(swarm_join_metrics).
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
    Identity=fun(#{<<"seq">> := Seq}=R) -> {key(R),Seq} end,
    swarm_observation_graph:build(Items,Identity,fun maps:merge/2,fun summary/1).

summary(Rows) ->
    Latest=maps:values(maps:from_list([{key(R),R} || R <- Rows])),
    AtTarget=length([ok || #{<<"count">> := N,<<"target">> := T} <- Latest,N>=T]),
    #{<<"attempts">> => length(Latest),<<"at_target">> => AtTarget,
          <<"half_ms">> => timing(<<"half_ms">>,Latest),<<"full_ms">> => timing(<<"full_ms">>,Latest)}.

key(#{<<"session">> := Session,<<"device">> := Device,<<"started_ms">> := Start,<<"attempt">> := Attempt}) ->
    {Session,Device,Start,Attempt}.

timing(Key,Rows) ->
    Values=[V || R <- Rows,V <- [maps:get(Key,R)],is_integer(V)],
    Count=length(Values),Total=lists:sum(Values),
    #{<<"count">> => Count,<<"sum">> => Total,<<"missing">> => length(Rows)-Count,
      <<"mean">> => case Count of 0 -> null;_ -> Total/Count end,
      <<"max">> => case Values of [] -> null;_ -> lists:max(Values) end}.
