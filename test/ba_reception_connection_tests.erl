-module(ba_reception_connection_tests).
-include_lib("eunit/include/eunit.hrl").

%% Own process: these use it as the owner, and its mailbox must be empty.
bounded_delivery_test_() -> {spawn,fun bounded_delivery/0}.
bounded_delivery() ->
    URL = <<"wss://reception.example/reception">>,
    Frame = iolist_to_binary(json:encode(#{op => <<"delivery">>,from => <<"peer">>,
        mailbox => <<"cap">>,payload => #{session => <<"session">>}})),
    S = #{owner => self(),url => URL,conn => self(),stream => stream,boxes => #{<<"cap">> => <<"session">>}},
    %% An owner with a full mailbox is not sent more.
    [self() ! filler || _ <- lists:seq(1,64)],
    ?assertMatch({noreply,#{diagnostics := #{last_error := reception_owner_overloaded}}},
                 ba_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},S)),
    [receive filler -> ok end || _ <- lists:seq(1,64)],
    receive {reception,_,{delivery,_,_,_}} -> error(unbounded_delivery) after 0 -> ok end,
    ?assertMatch({noreply,S},ba_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},S)),
    receive {reception,URL,{delivery,<<"peer">>,<<"cap">>,_}} -> ok after 1000 -> error(no_delivery) end.

reception_url_validation_test() ->
    ?assert(ba_reception_connection:valid_url(<<"wss://beamaudio.onrender.com/reception">>)),
    ?assertNot(ba_reception_connection:valid_url(<<"wss://beamaudio.onrender.com/">>)),
    ?assert(ba_reception_connection:valid_url(<<"wss://reception.example/reception">>)),
    ?assert(ba_reception_connection:valid_url(<<"ws://127.0.0.1:8765/reception">>)),
    [?assertNot(ba_reception_connection:valid_url(U)) || U <- [<<"ws://public.example/reception">>,
        <<"wss://user:secret@reception.example/reception">>, <<"wss://reception.example/reception#secret">>,
        <<"wss://reception.example/reception?x=y">>, <<"wss://reception.example/other">>, <<"not a URL">>]].

%% Own process: these use it as the owner, and its mailbox must be empty.
registration_refresh_reopens_mailboxes_and_recovers_on_timeout_test_() -> {spawn,fun registration_refresh_reopens_mailboxes_and_recovers_on_timeout/0}.
registration_refresh_reopens_mailboxes_and_recovers_on_timeout() ->
    URL= <<"wss://reception.example/reception">>, Ref=make_ref(),
    S=#{owner => self(),url => URL,conn => self(),stream => stream,ready => true,
        boxes => #{<<"cap">> => <<"session">>},watch => [],online => [],lookups => #{},
        backoff => 500,error => null,registration_check => Ref},
    {noreply,#{registration_check := FirstCheck,presence_pending := true}=Waiting}=
        ba_reception_connection:handle_info({timeout,Ref,check_registration},S),
    ?assertEqual(#{<<"op">> => <<"open">>,<<"session">> => <<"session">>,<<"mailbox">> => <<"cap">>},outgoing()),
    ?assertEqual(#{<<"op">> => <<"watch">>,<<"nodes">> => []},outgoing()),
    Frame=iolist_to_binary(json:encode(#{op => <<"presence">>,online => []})),
    {noreply,#{presence_pending := false}=Ready}=
        ba_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},Waiting),
    receive {reception,URL,{presence,[]}} -> ok after 1000 -> error(no_presence) end,
    erlang:cancel_timer(FirstCheck),
    {noreply,#{registration_check := SecondCheck}=Pending}=
        ba_reception_connection:handle_info({timeout,FirstCheck,check_registration},Ready),
    _=outgoing(),_=outgoing(),
    ?assertMatch({noreply,#{ready := false,conn := undefined,boxes := #{<<"cap">> := <<"session">>},
        diagnostics := #{last_error := registration_timeout}}},
        ba_reception_connection:handle_info({timeout,SecondCheck,check_registration},Pending)),
    receive {reception,URL,disconnected} -> ok after 1000 -> error(no_disconnect) end,
    receive connect -> ok after 1000 -> error(no_reconnect) end.

outgoing() ->
    receive {'$gen_cast',{ws_send,_,stream,{text,Frame}}} -> json:decode(Frame)
    after 1000 -> error(no_registration_frame) end.
