%% Distinguish a changed usable transport from path metadata/fallback churn.
%% Apple's hosts and the Android one (ConnectivityManager) describe a path alike.
-module(swarm_network_change).
-export([reconnect/1]).

reconnect(#{<<"source">> := Source,<<"previous">> := Before,<<"current">> := After})
        when Source=:=<<"NWPathMonitor">> orelse Source=:=<<"ConnectivityManager">>,is_map(Before),is_map(After) ->
    signature(Before)=/=signature(After);
%% Explicit host notifications without comparable path data keep their meaning.
reconnect(_) -> true.

signature(Path) ->
    Uses=binary:split(maps:get(<<"uses">>,Path,<<>>),<<",">>,[global]),
    %% Wi-Fi can remain the usable path while iOS adds/removes cellular fallback.
    Primary=case lists:member(<<"wifi">>,Uses) of true -> <<"wifi">>;false -> lists:sort(Uses) end,
    {maps:get(<<"status">>,Path,undefined),Primary,
     maps:get(<<"ipv4">>,Path,undefined),maps:get(<<"ipv6">>,Path,undefined),
     maps:get(<<"addresses">>,Path,undefined)}.
