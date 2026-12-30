%% Who this Device will not exchange anything with: the Devices it excluded
%% itself, and the Devices the Session banned (swarm_gossip:banned/1).
%% Excluded: this Device stops acting on that Device (its offers and streams
%% go); its records are still kept and passed on (PLAN 4d).
-module(swarm_exclusions).
-export([restore/1,avoid/3,avoided/0,neighbour_blocked/1]).
-export([blocked/1,excluded/1,exclusions/0,exclude/2]).

blocked(Peer) -> excluded(Peer) orelse swarm_gossip:banned(Peer).
excluded(Peer) -> lists:member(Peer,exclusions()).
exclusions() -> swarm_device_store:load(session_exclusions,[]).

%% Subscribers to swarm_exclusions_view (the Device's audio among them) react.
exclude(Peer,B) when is_boolean(B) ->
    Self=swarm_authentication:device_id(),
    case swarm_hex:valid(Peer,64) andalso Peer=/=Self andalso is_pid(swarm_session_scope:whereis(swarm_session)) of
        true ->
            Old=exclusions(),New=case B of true -> lists:usort([Peer|Old]);false -> lists:delete(Peer,Old) end,
            ok=swarm_device_store:save(session_exclusions,New),
            swarm_published_state:notify(swarm_exclusions_view);
        false -> {error,invalid_or_inactive_device}
    end.

%% Only direct neighbourhoods. Do not block messages from an indirect peer.
%% The Session owner loads the list before starting gossip and path workers.
restore(Session) ->
    swarm_device_store:save(session_avoid,maps:get(Session,swarm_settings:get(avoided_neighbours,#{}),[])).
avoided() -> swarm_device_store:load(session_avoid,[]).
neighbour_blocked(Peer) -> lists:member(Peer,avoided()) orelse blocked(Peer).

avoid(Session,Peer,Flag) ->
    Old=avoided(),
    New=case Flag of true -> lists:usort([Peer|Old]);false -> lists:delete(Peer,Old) end,
    swarm_settings:update(avoided_neighbours,fun(All) ->
        case New of [] -> maps:remove(Session,All);_ -> All#{Session => New} end
    end,#{}),
    swarm_device_store:save(session_avoid,New).
