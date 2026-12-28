-module(ba_stream_metrics).
-export([graph/1]).

graph(Items) ->
    swarm_observation_graph:build(Items,fun key/1,fun merge/2,fun summary/1).

key(#{<<"session">> := S,<<"device">> := D,<<"history_id">> := H,<<"seq">> := N}) -> {S,D,H,N}.

%% A playback row grows until its run ends: keep the longest read.
merge(#{<<"action">> := <<"playback">>,<<"playback">> := #{<<"to_ms">> := A}}=Old,
      #{<<"playback">> := #{<<"to_ms">> := B}}=New) -> case B>A of true -> New;false -> Old end;
%% A later read can resolve a decision whose next native report was pending.
merge(#{<<"playback">> := #{<<"status">> := <<"unknown">>}},New) -> New;
merge(Old,_) -> Old.

summary(All) ->
    {Runs,Rows}=lists:partition(fun(#{<<"action">> := A}) -> A=:= <<"playback">> end,All),
    Actions=[A || #{<<"action">> := A} <- Rows],
    %% One counter delta may explain several decisions on the same input.
    Windows=maps:values(maps:from_list([{{S,D,H,Id,From,To},P} ||
        #{<<"session">> := S,<<"device">> := D,<<"history_id">> := H,
          <<"details">> := #{<<"ssrc">> := Id},
          <<"playback">> := #{<<"from_ms">> := From,<<"to_ms">> := To}=P} <- Rows])),
    Outcomes=[Status || #{<<"status">> := Status} <- Windows],
    Unknown=length([ok || #{<<"playback">> := #{<<"status">> := <<"unknown">>}} <- Rows]),
    Sum=fun(Key) -> lists:sum([maps:get(Key,P) || P <- Windows]) end,
    #{<<"decisions">> => length(Rows),<<"actions">> => counts(Actions),
      <<"unknown_decisions">> => Unknown,<<"playback_windows">> => counts(Outcomes),
      <<"missing_frames">> => Sum(<<"missing_frames">>),<<"primary_changes">> => Sum(<<"primary_changes">>),
      <<"standby_recovered">> => Sum(<<"standby_recovered">>),
      %% Measured all the time, not only around decisions.
      <<"playback_ms">> => lists:foldl(fun(#{<<"playback">> := #{<<"status">> := K,<<"duration_ms">> := Ms}},M) ->
          maps:update_with(K,fun(N) -> N+Ms end,Ms,M) end,#{},Runs),
      <<"playback_missing_frames">> => lists:sum([N || #{<<"playback">> := #{<<"missing_frames">> := N}} <- Runs]),
      <<"playback_late">> => lists:sum([N || #{<<"playback">> := #{<<"late">> := N}} <- Runs])}.

counts(Values) -> lists:foldl(fun(K,M) -> maps:update_with(K,fun(N) -> N+1 end,1,M) end,#{},Values).
