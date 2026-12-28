-module(swarm_cose_tests).
-include_lib("eunit/include/eunit.hrl").

key() -> crypto:generate_key(eddsa,ed25519).

signed_bodies_round_trip_for_their_domain_only_test() ->
    {Pub,Priv}=key(),
    Body=#{<<"text">> => <<"hei ✓"/utf8>>,<<"raw">> => <<0,255,1>>,<<"none">> => null,<<"n">> => 9007199254740991,
           <<"yes">> => true,<<"nested">> => #{<<"x">> => 1.5}},
    Packet=swarm_cose:sign1(<<"test/v1">>,Body,Priv),
    ?assertEqual(Body,swarm_cose:verify1(<<"test/v1">>,Packet,Pub)),
    ?assertEqual(Body,swarm_cose:peek(Packet)),
    %% Another domain, another key or a changed byte fails.
    ?assertError(_,swarm_cose:verify1(<<"test/v2">>,Packet,Pub)),
    {Other,_}=key(),
    ?assertError(_,swarm_cose:verify1(<<"test/v1">>,Packet,Other)),
    Last=byte_size(Packet)-1,<<Head:Last/binary,B>> = Packet,
    ?assertError(_,swarm_cose:verify1(<<"test/v1">>,<<Head/binary,(B bxor 1)>>,Pub)).

hex_fields_travel_as_raw_bytes_test() ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(32)),
    Wire=swarm_cose:fields(to_wire,#{<<"from">> => Id},[{<<"from">>,64}]),
    ?assertEqual(#{<<"from">> => {bytes,binary:decode_hex(Id)}},Wire),
    ?assertEqual(#{<<"from">> => Id},swarm_cose:fields(from_wire,#{<<"from">> => binary:decode_hex(Id)},[{<<"from">>,64}])),
    ?assertError(_,swarm_cose:fields(to_wire,#{<<"from">> => <<"short">>},[{<<"from">>,64}])),
    ?assertError(_,swarm_cose:fields(from_wire,#{<<"from">> => <<1,2>>},[{<<"from">>,64}])).

sealed_messages_open_only_with_their_key_and_session_test() ->
    Key=crypto:strong_rand_bytes(32),
    Sealed=swarm_cose:encrypt0(Key,<<"session-a">>,<<"plain bytes">>),
    ?assertEqual(<<"plain bytes">>,swarm_cose:decrypt0(Key,<<"session-a">>,Sealed)),
    ?assertError(_,swarm_cose:decrypt0(Key,<<"session-b">>,Sealed)),
    ?assertError(_,swarm_cose:decrypt0(crypto:strong_rand_bytes(32),<<"session-a">>,Sealed)),
    %% Each seal has its own nonce.
    ?assertNotEqual(Sealed,swarm_cose:encrypt0(Key,<<"session-a">>,<<"plain bytes">>)).

malformed_input_is_refused_test() ->
    {Pub,_}=key(),
    [?assertError(_,swarm_cose:verify1(<<"d">>,Bad,Pub)) || Bad <-
        [<<>>,<<"garbage">>,swarm_cose:encode([1,2]),swarm_cose:encode(#{}),binary:copy(<<0>>,40000)]],
    ?assertError(_,swarm_cose:decrypt0(crypto:strong_rand_bytes(32),<<"s">>,<<"x">>)).
