-module(swarm_invitation_tests).
-include_lib("eunit/include/eunit.hrl").
-define(URL,<<"ws://127.0.0.1:4000/reception">>).
key() -> {Pub,Key}=crypto:generate_key(eddsa,ed25519),{binary:encode_hex(Pub),Key}.
strict_decode_test() ->
    ?assertException(error,_,swarm_json:decode(<<"{\"x\":1,\"x\":2}">>)),
    ?assertException(error,_,swarm_json:decode(binary:copy(<<"x">>,32769))),
    ?assertException(error,_,swarm_invitation:parse_invitation(<<"beamaudio://session/v5?ticket=old">>)).

%% A system Session's expiry is part of which Session it is.
system_link_test() ->
    {A,_}=key(),Seed=binary:encode_hex(crypto:strong_rand_bytes(16)),Secret=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Link=swarm_invitation:link(#{<<"authority">>=>A,<<"seed">>=>Seed,<<"expires">>=>2000000000,<<"secret">>=>Secret,<<"receptions">>=>[?URL]}),
    {Link,#{<<"expires">>:=2000000000,<<"nonce">>:=Nonce,<<"session">>:=Session}}=swarm_invitation:parse_invitation(Link),
    ?assertEqual(swarm_invitation:system_nonce(Seed,2000000000),Nonce),
    ?assertEqual(swarm_invitation:session_id(A,Nonce),Session),
    ?assert(swarm_invitation:is_system(Link)),
    %% Whoever joins by the link runs it as bare as its creator does.
    ?assert(swarm_join:system(#{mode => join,invitation => Link})),
    ?assert(swarm_join:system(#{seed => Seed})),
    %% The link rebuilds from its own parsed parts.
    ?assertEqual(Link,swarm_invitation:link(element(2,swarm_invitation:parse_invitation(Link)))),
    %% A later expiry written into the link names another Session.
    <<"beamaudio://s/",T/binary>>=Link,
    <<Head:65/binary,_:32,Tail/binary>>=base64:decode(T,#{mode => urlsafe,padding => false}),
    Forged = <<"beamaudio://s/",(base64:encode(<<Head/binary,2000000900:32,Tail/binary>>,#{mode => urlsafe,padding => false}))/binary>>,
    {_,#{<<"session">>:=Other}}=swarm_invitation:parse_invitation(Forged),
    ?assertNotEqual(Session,Other).

%% About 100 characters, no name or signature.
short_link_test() ->
    {A,_}=key(),Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),Secret=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Default= <<"wss://beamaudio.onrender.com/reception">>,
    I=#{<<"authority">>=>A,<<"nonce">>=>Nonce,<<"secret">>=>Secret,<<"receptions">>=>[Default]},
    Link=swarm_invitation:link(I),
    ?assertMatch(<<"beamaudio://s/",_/binary>>,Link),
    ?assert(byte_size(Link) =< 104),
    {Link,B}=swarm_invitation:parse_invitation(Link),
    ?assertEqual(maps:merge(I,#{<<"v">>=>1,<<"type">>=><<"invitation">>,<<"name">>=><<"Session">>,
        <<"remote_control">>=>false,<<"session">>=>swarm_invitation:session_id(A,Nonce)}),B),
    %% Marked remote control: the bit travels in the link itself.
    {_,B3}=swarm_invitation:parse_invitation(swarm_invitation:link(I#{<<"remote_control">>=>true})),
    ?assertEqual(true,maps:get(<<"remote_control">>,B3)),
    %% A non-default Reception travels in the link.
    {_,B2}=swarm_invitation:parse_invitation(swarm_invitation:link(I#{<<"receptions">>:=[?URL]})),
    ?assertEqual([?URL],maps:get(<<"receptions">>,B2)),
    %% A cut or wrong-version link is refused.
    ?assertException(error,_,swarm_invitation:parse_invitation(binary:part(Link,0,byte_size(Link)-8))),
    <<"beamaudio://s/",T/binary>>=Link,<<_,Rest/binary>>=base64:decode(T,#{mode => urlsafe,padding => false}),
    ?assertException(error,_,swarm_invitation:parse_invitation(<<"beamaudio://s/",(base64:encode(<<5,Rest/binary>>,#{mode => urlsafe,padding => false}))/binary>>)),
    %% The 128-bit secret works for the mailbox and the invitation key.
    ?assertEqual(32,byte_size(swarm_invitation:mailbox(Secret))).

%% A Device whose own default is another Reception reads and writes the same links.
link_does_not_depend_on_the_default_reception_test() ->
    {A,_}=key(),Hex=fun() -> binary:encode_hex(crypto:strong_rand_bytes(16)) end,
    Render= <<"wss://beamaudio.onrender.com/reception">>,Own= <<"wss://reception.example/reception">>,
    I=#{<<"authority">>=>A,<<"nonce">>=>Hex(),<<"secret">>=>Hex()},
    Link=fun(URLs) -> swarm_invitation:link(I#{<<"receptions">>=>URLs}) end,
    Read=fun(L) -> {_,B}=swarm_invitation:parse_invitation(L),maps:get(<<"receptions">>,B) end,
    Short=Link([Render]),
    Old=application:get_env(ba_device,default_reception_url),
    application:set_env(ba_device,default_reception_url,Own),
    try
        ?assertEqual(Own,swarm_invitation:default_reception()),
        ?assertEqual(Short,Link([Render])),
        [?assertEqual(URLs,Read(Link(URLs))) || URLs <- [[Render],[Own],[Own,Render]]]
    after
        case Old of {ok,V} -> application:set_env(ba_device,default_reception_url,V);_ -> application:unset_env(ba_device,default_reception_url) end
    end.

mailbox_depends_on_the_secret_test() ->
    S1=binary:copy(<<"B">>,32),S2=binary:copy(<<"C">>,32),
    ?assertNotEqual(swarm_invitation:mailbox(S1),swarm_invitation:mailbox(S2)),
    ?assertEqual(32,byte_size(swarm_invitation:mailbox(S1))).

%% Holding the link lets a Device sign its own join certificate; anyone checks
%% it against the public invitation key. It names one Device in one Session.
join_certificate_test() ->
    Session=binary:copy(<<"A">>,32),A=binary:copy(<<"B">>,64),B=binary:copy(<<"C">>,64),
    {Public,Private}=swarm_authentication:invitation_key(binary:copy(<<"5">>,32)),
    ?assertEqual({Public,Private},swarm_authentication:invitation_key(binary:copy(<<"5">>,32))),
    {Other,_}=swarm_authentication:invitation_key(binary:copy(<<"6">>,32)),
    Join=swarm_authentication:join(Session,A,Private),
    ?assert(swarm_authentication:joined(Session,A,Join,Public)),
    ?assertNot(swarm_authentication:joined(Session,B,Join,Public)),
    ?assertNot(swarm_authentication:joined(binary:copy(<<"D">>,32),A,Join,Public)),
    ?assertNot(swarm_authentication:joined(Session,A,Join,Other)),
    ?assertNot(swarm_authentication:joined(Session,A,<<"00">>,Public)).
