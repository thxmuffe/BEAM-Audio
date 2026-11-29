%% Who wrote a message, and whether it holds the invitation link. Every gossip
%% record and request is signed with its author's Device key (Ed25519) and
%% carries the author's join certificate: its Device ID signed with the
%% invitation key, which only link holders can derive. Session messages are
%% sealed with the envelope key, which Reception does not have. This proves
%% holding the link, not privileges: those are promises nobody checks (PLAN 4d).
-module(ba_authentication).
-export([identity/0,invitation_key/1,join/3,joined/4,envelope_key/1,seal_envelope/3,open_envelope/3,
         sign/2,verify/2]).
-define(DOMAIN,<<"beamaudio-session-membership/v1:">>).
-define(INVITATION_KEY,<<"beamaudio-session-invitation-key/v1:">>).
-define(JOIN,<<"beamaudio-session-join/v1:">>).
-define(ENVELOPE,<<"beamaudio-session-envelope/v1:">>).

%% This Device's key pair, from the seed its launcher supplies (BA_IDENTITY_SEED).
%% The private key never leaves the platform Keychain except as this seed.
identity() ->
    Hex = ba_settings:env("BA_IDENTITY_SEED"),
    Seed = binary:decode_hex(list_to_binary(Hex)),
    32 = byte_size(Seed),
    crypto:generate_key(eddsa, ed25519, Seed).

%% The invitation key is derived from the link's secret. A joining Device signs
%% its own ID with it; any Device checks that join certificate against the
%% public invitation key, per request.
invitation_key(Secret) ->
    true = secret(Secret),
    {Public,Private} = crypto:generate_key(eddsa,ed25519,crypto:hash(sha256,[?INVITATION_KEY,Secret])),
    {binary:encode_hex(Public),Private}.
join(Session,Device,Private) ->
    true = ba_hex:valid(Session,32) andalso ba_hex:valid(Device,64),
    binary:encode_hex(crypto:sign(eddsa,none,[?JOIN,Session,Device],[Private,ed25519])).
joined(Session,Device,Join,Invitation) ->
    ba_hex:valid(Join,128) andalso ba_hex:valid(Invitation,64) andalso
        crypto:verify(eddsa,none,[?JOIN,Session,Device],binary:decode_hex(Join),[binary:decode_hex(Invitation),ed25519]).

%% End-to-end key for Session messages: every link holder has it, Reception
%% does not. Signatures inside still prove who wrote each message.
envelope_key(Secret) -> true = secret(Secret),crypto:hash(sha256,[?ENVELOPE,Secret]).
%% COSE_Encrypt0 (ChaCha20/Poly1305, RFC 9052) bound to the Session; raw bytes.
seal_envelope(Key,Session,Plain) -> ba_cose:encrypt0(Key,Session,Plain).
open_envelope(Key,Session,Sealed) -> ba_cose:decrypt0(Key,Session,Sealed).

%% A signed JSON document (request board entries): the exact body bytes and
%% the author's Ed25519 signature.
sign(Body,Private) ->
    Data = iolist_to_binary(json:encode(Body)),
    Sig = crypto:sign(eddsa,none,[?DOMAIN,Data],[Private,ed25519]),
    Packet = iolist_to_binary(json:encode(#{<<"body">> => base64:encode(Data),<<"signature">> => binary:encode_hex(Sig)})),
    true = byte_size(Packet) =< 32768,Packet.
verify(Packet,Signer) when is_binary(Packet),byte_size(Packet) =< 32768 ->
    true = ba_hex:valid(Signer,64),E = ba_session_passport:decode(Packet),ba_session_passport:exact(E,[<<"body">>,<<"signature">>]),
    Sig = maps:get(<<"signature">>,E),true = ba_hex:valid(Sig,128),Data = base64:decode(maps:get(<<"body">>,E)),
    true = crypto:verify(eddsa,none,[?DOMAIN,Data],binary:decode_hex(Sig),[binary:decode_hex(Signer),ed25519]),
    ba_session_passport:decode(Data).

%% v6 links carry a 128-bit secret; v5 links carried 256 bits.
secret(Secret) -> ba_hex:valid(Secret,32) orelse ba_hex:valid(Secret,64).
