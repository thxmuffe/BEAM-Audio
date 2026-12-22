%% Who this Device will not exchange anything with: the Devices it excluded
%% itself, and the Devices the Session banned (ba_gossip:banned/1).
%% Excluded: this Device stops acting on that Device (its offers and streams
%% go); its records are still kept and passed on (PLAN 4d).
-module(ba_exclusions).
-export([blocked/1,excluded/1,exclusions/0,exclude/2]).

blocked(Peer) -> excluded(Peer) orelse ba_gossip:banned(Peer).
excluded(Peer) -> lists:member(Peer,exclusions()).
exclusions() -> ba_device_store:load(session_exclusions,[]).

%% Subscribers to ba_exclusions_view (the Device's audio among them) react.
exclude(Peer,B) when is_boolean(B) ->
    {Public,_}=ba_authentication:identity(),Self=binary:encode_hex(Public),
    case ba_hex:valid(Peer,64) andalso Peer=/=Self andalso is_pid(ba_session_scope:whereis(ba_session)) of
        true ->
            Old=exclusions(),New=case B of true -> lists:usort([Peer|Old]);false -> lists:delete(Peer,Old) end,
            ok=ba_device_store:save(session_exclusions,New),
            ba_published_state:notify(ba_exclusions_view);
        false -> {error,invalid_or_inactive_device}
    end.
