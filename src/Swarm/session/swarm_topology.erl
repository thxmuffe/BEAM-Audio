%% Pure decisions over sampled evidence. No network activity or membership changes.
-module(swarm_topology).
-export([rank/2,defer/1]).

%% Preserve caller order on ties, including an origin-first preference.
rank(Rows,Key) ->
    [Row || {_,Row} <- lists:keysort(1,[{Key(Row),Row} || Row <- Rows])].

%% The existing shared preference is a hint, never a reason to exclude a peer.
defer(#{status := timeout,timeouts := N}) when N>=2 -> true;
defer(#{availability := busy}) -> true;
defer(_) -> false.
