%% beamaudio statistics: accumulated receive/send counters of every Device in
%% the Session, from one collected graph. Counters run from each stream's start.
-module(ba_cli_statistics).
-export([run/1,summarize/1]).
-define(SUM,[packets,late,missing_frames,jumps,retry_requests,recovered,standby_recovered,primary_changes]).

run(A) ->
    case swarm_cli:list_origin(A) of
        none -> io:put_chars("No local Devices are running.\n");
        Name ->
            Wait=swarm_cli:timeout(#{timeout => maps:get(wait,A,"10s")}),
            Wait=<swarm_collection:max_ms() orelse throw({cli_error,2,#{error => <<"Statistics wait must be at most 120s.">>}}),
            Graph=maps:get(<<"result">>,swarm_cli:request(Name,
                #{<<"method">> => <<"session_connection_graph">>,<<"t_max_ms">> => Wait})),
            swarm_cli:emit(summarize(Graph))
    end.

%% One row per reporting Device, then totals over all of them.
summarize(Graph) ->
    Names=maps:get(<<"names">>,Graph,#{}),
    Devices=maps:get(<<"devices">>,Graph,#{}),
    Rows=[row(maps:get(Id,Names,Id),Id,maps:get(<<"audio">>,R,#{})) || {Id,R} <- lists:sort(maps:to_list(Devices))],
    Totals=lists:foldl(fun(#{receiving := Rx},Acc) ->
        lists:foldl(fun(K,A) -> A#{K => maps:get(K,A,0)+maps:get(K,Rx,0)} end,Acc,?SUM)
    end,#{},Rows),
    #{devices => Rows,
      reporting => length(Rows),expected => map_size(Names),totals => Totals}.

row(Name,Id,Audio) ->
    Speakers=maps:get(<<"speakers">>,Audio,[]),
    Rx=lists:foldl(fun(S,Acc) ->
        lists:foldl(fun(K,A) -> A#{K => maps:get(K,A,0)+maps:get(atom_to_binary(K),S,0)} end,Acc,?SUM)
    end,#{},Speakers),
    #{name => Name,id => Id,streams => length(Speakers),
      receiving => maps:merge(maps:from_keys(?SUM,0),Rx)}.
