%% A reducer can consume individual observations and overlapping subgraphs.
%% Summaries are derived from the union, never by averaging group averages.
-module(swarm_observation_graph).
-export([build/4]).

build(Items,Key,Merge,Summary) ->
    Add=fun Add(#{<<"observations">> := Rows},Acc) -> lists:foldl(Add,Acc,Rows);
            Add(Row,Acc) -> maps:update_with(Key(Row),fun(Old) -> Merge(Old,Row) end,Row,Acc)
        end,
    Rows=[Row || {_,Row} <- lists:sort(maps:to_list(lists:foldl(Add,#{},Items)))],
    #{<<"observations">> => Rows,<<"summary">> => Summary(Rows)}.
