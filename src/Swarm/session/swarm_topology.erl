%% Pure decisions over sampled evidence. No network activity or membership changes.
-module(swarm_topology).
-export([rank/2,defer/1,local/1]).

%% Preserve caller order on ties, including an origin-first preference.
rank(Rows,Key) ->
    [Row || {_,Row} <- lists:keysort(1,[{Key(Row),Row} || Row <- Rows])].

%% Exponential decay evaluated on demand. One miss cannot defer a peer.
%% A reply ends the streak. Raw counts remain available for diagnostics.
-define(HALF_LIFE_MS,30000).
-define(BUSY_MS,30000).
-define(LOCAL_MS,60000).

defer(#{availability := busy,availability_ms_ago := Age}) when is_integer(Age),Age < ?BUSY_MS -> true;
defer(#{status := timeout,miss_ages_ms := [_,_|_]=Ages}) ->
    lists:sum([math:pow(0.5,Age / ?HALF_LIFE_MS) || Age <- Ages]) >= 1.5;
defer(_) -> false.

local(#{route := local,route_ms_ago := Age}) when is_integer(Age),Age < ?LOCAL_MS -> true;
local(_) -> false.
