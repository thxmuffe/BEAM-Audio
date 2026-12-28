-module(swarm_device_facts_tests).
-include_lib("eunit/include/eunit.hrl").
%% Facts about other Devices come from a public capabilities read, one per Device,
%% and are kept only while the Device is wanted.

caps() ->
    #{<<"device_name">> => <<"Phone">>,<<"instance">> => <<"I">>,<<"revision">> => 1,<<"playback_control">> => <<"ask">>,
      <<"audio">> => #{<<"speaker">> => #{<<"consent">> => true,<<"state">> => <<"error">>,<<"available">> => false}}}.

a_read_answer_becomes_the_devices_facts_test() ->
    Peer=swarm:peer(swarm:current(),<<"A">>),Ref=make_ref(),
    Pending=#{facts => #{},asked => #{<<"A">> => {0,Ref}},wanted => #{}},
    {noreply,Pending}=swarm_device_facts:handle_info({swarm,make_ref(),{reply,Peer,caps()}},Pending),
    {noreply,S}=swarm_device_facts:handle_info({swarm,Ref,{reply,Peer,caps()}},Pending),
    {noreply,S}=swarm_device_facts:handle_info({swarm,Ref,{reply,Peer,#{}}},S),
    {reply,Facts,_}=swarm_device_facts:handle_call({get,[<<"A">>]},undefined,S),
    ?assertEqual(#{<<"A">> => #{<<"name">> => <<"Phone">>,<<"playback_control">> => <<"ask">>,<<"audio_error">> => true}},Facts).

invalid_peer_completes_without_sending_test() ->
    Peer=swarm:peer(swarm:current(),<<"bad">>),
    {ok,Ref}=swarm:request(Peer,read,#{<<"read">> => <<"capabilities">>,<<"metrics">> => false}),
    receive {swarm,Ref,{done,invalid_request}} -> ok after 1000 -> error(no_error) end.

a_failed_read_leaves_no_facts_test() ->
    {noreply,S}=swarm_device_facts:handle_info({swarm,make_ref(),{done,timeout}},#{facts => #{},asked => #{}}),
    ?assertEqual(#{},maps:get(facts,S)).

facts_of_unwanted_devices_are_dropped_test() ->
    Now=erlang:monotonic_time(millisecond),
    S=#{facts => #{<<"A">> => #{<<"name">> => <<"A">>},<<"B">> => #{<<"name">> => <<"B">>}},asked => #{},
        wanted => #{<<"B">> => Now-61000}},
    {reply,Facts,Next}=swarm_device_facts:handle_call({get,[<<"A">>]},undefined,S),
    ?assertEqual([<<"A">>],maps:keys(Facts)),
    ?assertEqual([<<"A">>],maps:keys(maps:get(facts,Next))).

%% The graph and the Device list want different Devices, in turn, every second.
one_caller_does_not_make_anothers_devices_be_read_again_test() ->
    Now=erlang:monotonic_time(millisecond),
    Asked=#{<<"A">> => {Now,make_ref()},<<"B">> => {Now,make_ref()}},
    Facts=#{<<"C">> => #{<<"name">> => <<"C">>}},
    S=#{facts => Facts,asked => Asked,wanted => maps:from_keys([<<"A">>,<<"B">>,<<"C">>],Now)},
    {reply,None,Next}=swarm_device_facts:handle_call({get,[<<"A">>]},undefined,S),
    ?assertEqual(#{},None),
    ?assertMatch(#{facts := Facts,asked := Asked},Next),
    {reply,Known,Last}=swarm_device_facts:handle_call({get,[<<"A">>,<<"B">>,<<"C">>]},undefined,Next),
    ?assertEqual(Facts,Known),
    ?assertMatch(#{asked := Asked},Last).
