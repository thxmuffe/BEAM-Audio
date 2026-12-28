%% Who may read gossip: every message between Devices is sealed for the
%% Session (COSE_Encrypt0 under the Session's envelope key), under its own
%% associated data so it is never mistaken for a Session-control packet.
%% Who said a record is a separate question, answered by its signature
%% (swarm_gossip_record:sign/5 and check/3); a sealed message may carry records
%% signed by many authors.
-module(swarm_gossip_seal).
-export([seal/3,open/3]).
-define(AAD,<<"beamaudio-gossip/v1:">>).

seal(Key,Session,Payload) -> swarm_cose:encrypt0(Key,<<?AAD/binary,Session/binary>>,swarm_cose:encode(Payload)).

%% The payload, or an exception for anything not sealed for this Session.
open(Key,Session,Sealed) -> swarm_cose:decode(swarm_cose:decrypt0(Key,<<?AAD/binary,Session/binary>>,Sealed)).
