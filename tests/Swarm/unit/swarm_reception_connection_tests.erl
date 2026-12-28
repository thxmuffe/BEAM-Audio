-module(swarm_reception_connection_tests).
-export([resolve/1]).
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
                 swarm_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},S)),
    [receive filler -> ok end || _ <- lists:seq(1,64)],
    receive {reception,_,{delivery,_,_,_}} -> error(unbounded_delivery) after 0 -> ok end,
    ?assertMatch({noreply,S},swarm_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},S)),
    receive {reception,URL,{delivery,<<"peer">>,<<"cap">>,_}} -> ok after 1000 -> error(no_delivery) end.

reception_url_validation_test() ->
    ?assert(swarm_reception_connection:valid_url(<<"wss://beamaudio.onrender.com/reception">>)),
    ?assertNot(swarm_reception_connection:valid_url(<<"wss://beamaudio.onrender.com/">>)),
    ?assert(swarm_reception_connection:valid_url(<<"wss://reception.example/reception">>)),
    ?assert(swarm_reception_connection:valid_url(<<"ws://127.0.0.1:8765/reception">>)),
    [?assertNot(swarm_reception_connection:valid_url(U)) || U <- [<<"ws://public.example/reception">>,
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
        swarm_reception_connection:handle_info({timeout,Ref,check_registration},S),
    ?assertEqual(#{<<"op">> => <<"open">>,<<"session">> => <<"session">>,<<"mailbox">> => <<"cap">>},outgoing()),
    ?assertEqual(#{<<"op">> => <<"watch">>,<<"nodes">> => []},outgoing()),
    Frame=iolist_to_binary(json:encode(#{op => <<"presence">>,online => []})),
    {noreply,#{presence_pending := false}=Ready}=
        swarm_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},Waiting),
    receive {reception,URL,{presence,[]}} -> ok after 1000 -> error(no_presence) end,
    erlang:cancel_timer(FirstCheck),
    {noreply,#{registration_check := SecondCheck}=Pending}=
        swarm_reception_connection:handle_info({timeout,FirstCheck,check_registration},Ready),
    _=outgoing(),_=outgoing(),
    ?assertMatch({noreply,#{ready := false,conn := undefined,boxes := #{<<"cap">> := <<"session">>},
        diagnostics := #{last_error := registration_timeout}}},
        swarm_reception_connection:handle_info({timeout,SecondCheck,check_registration},Pending)),
    receive {reception,URL,disconnected} -> ok after 1000 -> error(no_disconnect) end,
    receive connect -> ok after 1000 -> error(no_reconnect) end.

outgoing() ->
    receive {'$gen_cast',{ws_send,_,stream,{text,Frame}}} -> json:decode(Frame)
    after 1000 -> error(no_registration_frame) end.

resolve(Host) ->
    whereis(ice_resolver_test) ! {resolved_host,Host},
    {ok,inet}.

platform_ice_resolution_test() ->
    register(ice_resolver_test,self()),
    Old=application:get_env(ba_device,reception_resolver),
    Stun=application:get_env(ba_device,direct_stun_urls),
    Owned=ets:whereis(swarm_turn)=:=undefined,
    [ets:new(swarm_turn,[named_table,public]) || Owned],
    try
        application:set_env(ba_device,reception_resolver,{?MODULE,resolve}),
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example:3478">>]),
        S=#{url => <<"wss://desk.example/reception">>,conn => undefined,resolving => undefined},
        {noreply,_}=swarm_reception_connection:handle_info(connect,S),
        receive {resolved_host,<<"stun.example">>} -> ok after 1000 -> error(no_stun) end,
        Frame=iolist_to_binary(json:encode(#{op => turn,v => 1,servers => [#{host => <<"relay.example">>,
            port => 3478,username => <<"test">>,credential => <<"test">>,expires => 0}]})),
        {noreply,_}=swarm_reception_connection:handle_info({gun_ws,self(),stream,{text,Frame}},S#{conn := self(),stream => stream}),
        receive {resolved_host,<<"relay.example">>} -> ok after 1000 -> error(no_turn) end
    after
        unregister(ice_resolver_test),
        [ets:delete(swarm_turn) || Owned],
        [case V of undefined -> application:unset_env(ba_device,K);{ok,A} -> application:set_env(ba_device,K,A) end
            || {K,V} <- [{reception_resolver,Old},{direct_stun_urls,Stun}]]
    end.
