%% Who wrote a message, and whether it holds the invitation link. Every gossip
%% record and request is signed with its author's Device key (Ed25519) and
%% carries the author's join certificate: its Device ID signed with the
%% invitation key, which only link holders can derive. Session messages are
%% sealed with the envelope key, which Reception does not have. This proves
%% holding the link, not privileges: those are promises nobody checks (PLAN 4d).
-module(swarm_authentication).
-export([identity/0,device_id/0,invitation_key/1,join/3,joined/4,envelope_key/1]).
-define(INVITATION_KEY,<<"beamaudio-session-invitation-key/v1:">>).
-define(JOIN,<<"beamaudio-session-join/v1:">>).
-define(ENVELOPE,<<"beamaudio-session-envelope/v1:">>).

%% This Device's key pair, from the seed its launcher supplies (BA_IDENTITY_SEED).
%% The private key never leaves the platform Keychain except as this seed.
identity() ->
    Hex = swarm_settings:env("BA_IDENTITY_SEED"),
    Seed = binary:decode_hex(list_to_binary(Hex)),
    32 = byte_size(Seed),
    crypto:generate_key(eddsa, ed25519, Seed).

%% This Device's ID, as others know it: its public key.
device_id() -> {Public,_}=identity(),binary:encode_hex(Public).

%% The invitation key is derived from the link's secret. A joining Device signs
%% its own ID with it; any Device checks that join certificate against the
%% public invitation key, per request.
invitation_key(Secret) ->
    true = secret(Secret),
    {Public,Private} = crypto:generate_key(eddsa,ed25519,crypto:hash(sha256,[?INVITATION_KEY,Secret])),
    {binary:encode_hex(Public),Private}.
join(Session,Device,Private) ->
    true = swarm_hex:valid(Session,32) andalso swarm_hex:valid(Device,64),
    binary:encode_hex(crypto:sign(eddsa,none,[?JOIN,Session,Device],[Private,ed25519])).
joined(Session,Device,Join,Invitation) ->
    swarm_hex:valid(Join,128) andalso swarm_hex:valid(Invitation,64) andalso
        crypto:verify(eddsa,none,[?JOIN,Session,Device],binary:decode_hex(Join),[binary:decode_hex(Invitation),ed25519]).

%% End-to-end key for Session messages: every link holder has it, Reception
%% does not. Signatures inside still prove who wrote each message.
envelope_key(Secret) -> true = secret(Secret),crypto:hash(sha256,[?ENVELOPE,Secret]).

%% The link's secret: 128 bits.
secret(Secret) -> swarm_hex:valid(Secret,32).
