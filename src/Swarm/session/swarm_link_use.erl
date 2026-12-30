%% Which neighbours' links an application is using now, so that Swarm leaves
%% them in place (docs/NEIGHBOUR-SWAPS.md). One owner per Session publishes;
%% its list goes away with it. Swarm does not know what travels over them.
-module(swarm_link_use).
-export([open/0,publish/1,peers/0]).

open() -> swarm_published_state:open(?MODULE).
publish(Peers) -> swarm_published_state:publish(?MODULE,lists:usort(Peers)).
peers() -> swarm_published_state:get(?MODULE,[],[]).
