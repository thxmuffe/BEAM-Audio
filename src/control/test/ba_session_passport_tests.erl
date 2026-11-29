-module(ba_session_passport_tests).
-include_lib("eunit/include/eunit.hrl").
-define(URL,<<"ws://127.0.0.1:4000/reception">>).
key() -> {Pub,Key}=crypto:generate_key(eddsa,ed25519),{binary:encode_hex(Pub),Key}.
invitation(Creator,Key) ->
    Nonce=binary:copy(<<"A">>,32),
    I=#{<<"v">>=>1,<<"type">>=><<"invitation">>,<<"name">>=><<"Test gathering">>,<<"authority">>=>Creator,
        <<"nonce">>=>Nonce,<<"session">>=>ba_session_passport:session_id(Creator,Nonce),
        <<"secret">>=>binary:copy(<<"B">>,64),<<"receptions">>=>[?URL]},
    {I,ba_session_passport:sign(I,Key)}.

strict_decode_test() ->
    ?assertException(error,_,ba_session_passport:decode(<<"{\"x\":1,\"x\":2}">>)),
    ?assertException(error,_,ba_session_passport:decode(binary:copy(<<"x">>,32769))),
    ?assertException(error,_,ba_session_passport:parse_invitation(<<"beamaudio://session/v2?cookie=old">>)).

link_names_its_creator_test() ->
    {A,Key}=key(),{I,Packet}=invitation(A,Key),Link=ba_session_passport:invitation(Packet),
    ?assertMatch(<<"beamaudio://session/v5?",_/binary>>,Link),
    ?assertEqual({Packet,I},ba_session_passport:parse_invitation(Link)),
    %% The Session ID must follow from the signer's key: no squatting another ID.
    {B,BKey}=key(),
    Squat=ba_session_passport:invitation(ba_session_passport:sign(I#{<<"authority">> := B},BKey)),
    ?assertException(error,_,ba_session_passport:parse_invitation(Squat)),
    Forged=ba_session_passport:invitation(ba_session_passport:sign(I,BKey)),
    ?assertException(error,_,ba_session_passport:parse_invitation(Forged)),
    %% Tampering with the signature or the body is refused.
    #{query := Q}=uri_string:parse(Link),[{<<"ticket">>,Ticket}]=uri_string:dissect_query(Q),
    Raw=base64:decode(Ticket,#{mode => urlsafe,padding => false}),
    <<First,Rest/binary>>=Raw,N=byte_size(Raw)-1,<<Prefix:N/binary,Last>>=Raw,
    [?assertException(error,_,ba_session_passport:parse_invitation(<<"beamaudio://session/v5?ticket=",
        (base64:encode(Bad,#{mode => urlsafe,padding => false}))/binary>>))
        || Bad <- [<<(First bxor 1),Rest/binary>>,<<Prefix/binary,(Last bxor 1)>>]],
    %% Earlier formats named the inviter; they are no longer accepted.
    ?assertException(error,_,ba_session_passport:parse_invitation(binary:replace(Link,<<"/v5">>,<<"/v4">>))),
    ?assertException(error,_,ba_session_passport:parse_invitation(binary:replace(Link,<<"beamaudio:">>,<<"https:">>))).

%% v6: about 100 characters, same fields as v5 after parsing, no name or signature.
short_link_test() ->
    {A,_}=key(),Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),Secret=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Default=ba_session_passport:default_reception(),
    I=#{<<"authority">>=>A,<<"nonce">>=>Nonce,<<"secret">>=>Secret,<<"receptions">>=>[Default]},
    Link=ba_session_passport:link(I),
    ?assertMatch(<<"beamaudio://s/",_/binary>>,Link),
    ?assert(byte_size(Link) =< 104),
    {Link,B}=ba_session_passport:parse_invitation(Link),
    ?assertEqual(maps:merge(I,#{<<"v">>=>1,<<"type">>=><<"invitation">>,<<"name">>=><<"Session">>,
        <<"session">>=>ba_session_passport:session_id(A,Nonce)}),B),
    %% A non-default Reception travels in the link.
    {_,B2}=ba_session_passport:parse_invitation(ba_session_passport:link(I#{<<"receptions">>:=[?URL]})),
    ?assertEqual([?URL],maps:get(<<"receptions">>,B2)),
    %% A cut or wrong-version link is refused.
    ?assertException(error,_,ba_session_passport:parse_invitation(binary:part(Link,0,byte_size(Link)-8))),
    <<"beamaudio://s/",T/binary>>=Link,<<_,Rest/binary>>=base64:decode(T,#{mode => urlsafe,padding => false}),
    ?assertException(error,_,ba_session_passport:parse_invitation(<<"beamaudio://s/",(base64:encode(<<5,Rest/binary>>,#{mode => urlsafe,padding => false}))/binary>>)),
    %% The 128-bit secret works for the mailbox and the invitation key.
    ?assertEqual(32,byte_size(ba_session_passport:mailbox(Secret))).

mailbox_depends_on_the_secret_test() ->
    S1=binary:copy(<<"B">>,64),S2=binary:copy(<<"C">>,64),
    ?assertNotEqual(ba_session_passport:mailbox(S1),ba_session_passport:mailbox(S2)),
    ?assertEqual(32,byte_size(ba_session_passport:mailbox(S1))).

%% Holding the link lets a Device sign its own join certificate; anyone checks
%% it against the public invitation key. It names one Device in one Session.
join_certificate_test() ->
    Session=binary:copy(<<"A">>,32),A=binary:copy(<<"B">>,64),B=binary:copy(<<"C">>,64),
    {Public,Private}=ba_session_passport:invitation_key(binary:copy(<<"5">>,32)),
    ?assertEqual({Public,Private},ba_session_passport:invitation_key(binary:copy(<<"5">>,32))),
    {Other,_}=ba_session_passport:invitation_key(binary:copy(<<"6">>,32)),
    Join=ba_session_passport:join(Session,A,Private),
    ?assert(ba_session_passport:joined(Session,A,Join,Public)),
    ?assertNot(ba_session_passport:joined(Session,B,Join,Public)),
    ?assertNot(ba_session_passport:joined(binary:copy(<<"D">>,32),A,Join,Public)),
    ?assertNot(ba_session_passport:joined(Session,A,Join,Other)),
    ?assertNot(ba_session_passport:joined(Session,A,<<"00">>,Public)).
