%% A local shorthand only (AVOIN plan, 2026-12-31): a name this Device gives to
%% one Session's invitation link, so a command can later name the Session by
%% that name instead of repeating its link. Never gossiped, never resolved
%% into a Device list -- a group is a name for a gossip channel to send into,
%% not a roster (DESIGN: no Device knows the whole Session).
-module(swarm_remote_groups).
-export([set/2,get/1,list/0,forget/1]).
%% "" is the default group, used when a command names none.
set(Name,Link) when is_binary(Name),is_binary(Link) ->
    swarm_settings:update(remote_groups,fun(G) -> G#{Name => Link} end,#{}).
get(Name) when is_binary(Name) -> maps:find(Name,swarm_settings:get(remote_groups,#{})).
list() -> swarm_settings:get(remote_groups,#{}).
forget(Name) when is_binary(Name) -> swarm_settings:update(remote_groups,fun(G) -> maps:remove(Name,G) end,#{}).
