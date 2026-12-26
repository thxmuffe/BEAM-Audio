-module(ba_chat_command_tests).
-include_lib("eunit/include/eunit.hrl").

requests_to_every_device_test_() ->
    D=fun ba_chat_command:decode/1,
    [?_assertEqual({ask,{<<"preset">>,<<"friendly">>}},D(<<" /Friendly ">>)),
     [?_assertEqual({ask,{<<"volume">>,85}},D(T)) || T <- [<<"/volume 85%">>,<<"/volume 85">>,<<"/volume  85 %">>]],
     [?_assertMatch({usage,_},D(T)) || T <- [<<"/volume">>,<<"/volume 0">>,<<"/volume 101%">>,<<"/volume loud">>]],
     [?_assertEqual({ask,{<<"speaker">>,To}},D(<<"/speaker ",To/binary>>)) || To <- [<<"external">>,<<"system">>]],
     [?_assertEqual({offset,Ms},D(T)) || {T,Ms} <- [{<<"/offset 5">>,5.0},{<<"/offset +5 ms">>,5.0},{<<"/offset -2.5ms">>,-2.5},{<<"/Offset 0,25">>,0.25}]],
     [?_assertMatch({usage,_},D(T)) || T <- [<<"/offset">>,<<"/offset 0">>,<<"/offset 201">>,<<"/offset more">>]],
     ?_assertEqual({message,<<"/offsets 5">>},D(<<"/offsets 5">>)),
     ?_assertMatch({usage,_},D(<<"/speaker klipsch">>)),
     ?_assertEqual({ask,{<<"approve">>,[<<"calibration">>,<<"speaker">>]}},D(<<"/config auto-approve: calibration, Speaker">>)),
     [?_assertMatch({usage,_},D(T)) || T <- [<<"/config">>,<<"/config auto-approve:">>,<<"/config auto-approve: microphone">>,
                                             <<"/config auto-approve: speaker, config_requests">>]],
     [?_assertEqual({message,T},D(T)) || T <- [<<"/volumes 5">>,<<"/friendly people">>,<<"hello /volume 5">>]]].

only_well_formed_requests_are_kept_test() ->
    Check=fun(T,V) -> {_,_,_,F}=ba_config_request:gossip_topic(T),F(V) end,
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    ok=Check(<<"config_request:volume">>,#{<<"id">> => Id,<<"value">> => 85}),
    ok=Check(<<"config_result:volume">>,#{<<"value">> => 85,<<"status">> => <<"done">>}),
    [?assertError(_,Check(<<"config_request:",K/binary>>,#{<<"id">> => Id,<<"value">> => V}))
     || {K,V} <- [{<<"volume">>,101},{<<"preset">>,<<"strict">>},{<<"approve">>,[<<"microphone">>]},{<<"other">>,1}]].

external_speaker_test() ->
    O=fun(Id,Kind) -> maps:merge(#{id => Id,onboard => false,bluetooth => false,hdmi => false},maps:from_list([{K,true} || K <- [Kind]])) end,
    Onboard=O(<<"mac">>,onboard),Tv=O(<<"tv">>,hdmi),Bt=O(<<"klipsch">>,bluetooth),Usb=O(<<"usb">>,usb),
    ?assertEqual(<<"klipsch">>,ba_config_request:external(Onboard,[Onboard,Tv,Usb,Bt])),
    ?assertEqual(<<"usb">>,ba_config_request:external(Onboard,[Onboard,Tv,Usb])),
    ?assertEqual(in_use,ba_config_request:external(Tv,[Tv,Bt])),
    ?assertEqual(none,ba_config_request:external(Onboard,[Onboard])).
