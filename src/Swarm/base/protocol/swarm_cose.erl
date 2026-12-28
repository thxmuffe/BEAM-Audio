%% Compact signed and sealed Session messages: CBOR (RFC 8949) structures with
%% COSE (RFC 9052) signing and encryption. One gossip datagram fits about
%% 1.2 kB, the size that crosses networks without IP fragmentation (PLAN 4c).
%%
%%   sign1/3, verify1/3:    COSE_Sign1 with EdDSA (Ed25519); Domain is the
%%                          external AAD, separating kinds of signed objects.
%%   encrypt0/3, decrypt0/3: COSE_Encrypt0 with ChaCha20/Poly1305; AAD binds
%%                          the ciphertext to its Session.
%%
%% Bodies are maps of text keys. Binaries that are UTF-8 travel as CBOR text,
%% others as byte strings; null travels as CBOR null. fields/3 turns named hex
%% fields into raw bytes on the wire and back, so callers keep hex IDs.
-module(swarm_cose).
-export([sign1/3,verify1/3,peek/1,encrypt0/3,decrypt0/3,encode/1,decode/1,fields/3]).
-define(MAX,32768).
-define(EDDSA,-8).
-define(CHACHA20_POLY1305,24).

sign1(Domain,Body,Private) ->
    Protected=cbor(#{1 => ?EDDSA}),Payload=cbor(to_cbor(Body)),
    Signature=crypto:sign(eddsa,none,sig_structure(Protected,Domain,Payload),[Private,ed25519]),
    cbor([bytes(Protected),#{},bytes(Payload),bytes(Signature)]).

%% The body, if Public (32 raw bytes) signed it for Domain; else an error.
verify1(Domain,Packet,Public) when is_binary(Packet),byte_size(Packet) =< ?MAX ->
    [{bytes,Protected},#{},{bytes,Payload},{bytes,Signature}]=raw(Packet),
    #{1 := ?EDDSA}=raw(Protected),
    true=crypto:verify(eddsa,none,sig_structure(Protected,Domain,Payload),Signature,[Public,ed25519]),
    decode(Payload).

%% The body of a COSE_Sign1 without checking it: only to learn who to verify it as.
peek(Packet) when is_binary(Packet),byte_size(Packet) =< ?MAX ->
    [{bytes,_},#{},{bytes,Payload},{bytes,_}]=raw(Packet),
    decode(Payload).

encrypt0(Key,AAD,Plain) ->
    Protected=cbor(#{1 => ?CHACHA20_POLY1305}),Nonce=crypto:strong_rand_bytes(12),
    {Cipher,Tag}=crypto:crypto_one_time_aead(chacha20_poly1305,Key,Nonce,Plain,enc_structure(Protected,AAD),true),
    cbor([bytes(Protected),#{5 => bytes(Nonce)},bytes(<<Cipher/binary,Tag/binary>>)]).

decrypt0(Key,AAD,Sealed) when is_binary(Sealed),byte_size(Sealed) =< ?MAX ->
    [{bytes,Protected},#{5 := {bytes,Nonce}},{bytes,Both}]=raw(Sealed),
    #{1 := ?CHACHA20_POLY1305}=raw(Protected),
    true=byte_size(Nonce)=:=12 andalso byte_size(Both)>=16,
    CipherSize=byte_size(Both)-16,<<Cipher:CipherSize/binary,Tag:16/binary>> = Both,
    case crypto:crypto_one_time_aead(chacha20_poly1305,Key,Nonce,Cipher,enc_structure(Protected,AAD),Tag,false) of
        error -> error(envelope_rejected);
        Plain -> Plain
    end.

%% RFC 9052 4.4 and 5.3: what is signed and what is authenticated.
sig_structure(Protected,Domain,Payload) -> cbor([<<"Signature1">>,bytes(Protected),bytes(Domain),bytes(Payload)]).
enc_structure(Protected,AAD) -> cbor([<<"Encrypt0">>,bytes(Protected),bytes(AAD)]).

%% Hex fields of a body as raw bytes (to_wire) or back (from_wire), with their lengths checked.
fields(to_wire,Body,Specs) ->
    lists:foldl(fun({K,N},M) -> V=maps:get(K,M),true=swarm_hex:valid(V,N),M#{K := {bytes,binary:decode_hex(V)}} end,Body,Specs);
fields(from_wire,Body,Specs) ->
    lists:foldl(fun({K,N},M) -> V=maps:get(K,M),true=is_binary(V) andalso byte_size(V)*2=:=N,M#{K := binary:encode_hex(V)} end,Body,Specs).

encode(Term) -> cbor(to_cbor(Term)).
decode(Data) when is_binary(Data),byte_size(Data) =< ?MAX -> from_cbor(raw(Data)).

%% ---- CBOR mapping ------------------------------------------------------------------
cbor(Term) -> 'Elixir.CBOR':encode(elixir(Term)).
raw(Data) ->
    {ok,Term,<<>>}='Elixir.CBOR':decode(Data),
    erlang_term(Term).
bytes(B) -> {bytes,B}.

%% Erlang term <-> the cbor library's terms: {bytes,B} is a byte string, null is nil.
elixir({bytes,B}) -> #{'__struct__' => 'Elixir.CBOR.Tag',tag => bytes,value => B};
elixir(null) -> nil;
elixir(M) when is_map(M) -> maps:from_list([{elixir(K),elixir(V)} || {K,V} <- maps:to_list(M)]);
elixir(L) when is_list(L) -> [elixir(X) || X <- L];
elixir(X) -> X.
erlang_term(#{'__struct__' := 'Elixir.CBOR.Tag',tag := bytes,value := B}) -> {bytes,B};
erlang_term(#{'__struct__' := _}) -> error(unsupported_cbor);
erlang_term(nil) -> null;
erlang_term(M) when is_map(M) -> maps:from_list([{erlang_term(K),erlang_term(V)} || {K,V} <- maps:to_list(M)]);
erlang_term(L) when is_list(L) -> [erlang_term(X) || X <- L];
erlang_term(X) when is_binary(X);is_integer(X);is_float(X);is_boolean(X) -> X;
erlang_term(_) -> error(unsupported_cbor).

%% Bodies: UTF-8 binaries as text, others as bytes; byte strings decode to binaries.
to_cbor(B) when is_binary(B) ->
    case unicode:characters_to_binary(B) of B -> B;_ -> {bytes,B} end;
to_cbor({bytes,_}=B) -> B;
to_cbor(M) when is_map(M) -> maps:from_list([{to_cbor(K),to_cbor(V)} || {K,V} <- maps:to_list(M)]);
to_cbor(L) when is_list(L) -> [to_cbor(X) || X <- L];
to_cbor(X) -> X.
from_cbor({bytes,B}) -> B;
from_cbor(M) when is_map(M) -> maps:from_list([{from_cbor(K),from_cbor(V)} || {K,V} <- maps:to_list(M)]);
from_cbor(L) when is_list(L) -> [from_cbor(X) || X <- L];
from_cbor(X) -> X.
