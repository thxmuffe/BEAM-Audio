-module(ba_reception_connection_tests).
-include_lib("eunit/include/eunit.hrl").

bounded_delivery_test() ->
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
