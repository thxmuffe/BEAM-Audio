-module(ba_device_facts_tests).
-include_lib("eunit/include/eunit.hrl").
%% Facts about other Devices come from a public capabilities read, one per Device,
%% and are kept only while the Device is wanted.

caps() ->
    #{<<"device_name">> => <<"Phone">>,<<"instance">> => <<"I">>,<<"revision">> => 1,<<"playback_control">> => <<"ask">>,
      <<"audio">> => #{<<"speaker">> => #{<<"consent">> => true,<<"state">> => <<"error">>,<<"available">> => false}}}.

a_read_answer_becomes_the_devices_facts_test() ->
    {noreply,S}=ba_device_facts:handle_info({facts,<<"A">>,{ok,caps()}},#{facts => #{},asked => #{}}),
    {reply,Facts,_}=ba_device_facts:handle_call({get,[<<"A">>]},undefined,S),
    ?assertEqual(#{<<"A">> => #{<<"name">> => <<"Phone">>,<<"playback_control">> => <<"ask">>,<<"audio_error">> => true}},Facts).

a_failed_read_leaves_no_facts_test() ->
    {noreply,S}=ba_device_facts:handle_info({facts,<<"A">>,{error,timeout}},#{facts => #{},asked => #{}}),
    ?assertEqual(#{},maps:get(facts,S)).

facts_of_unwanted_devices_are_dropped_test() ->
    S=#{facts => #{<<"A">> => #{<<"name">> => <<"A">>},<<"B">> => #{<<"name">> => <<"B">>}},asked => #{}},
    {reply,Facts,Next}=ba_device_facts:handle_call({get,[<<"A">>]},undefined,S),
    ?assertEqual([<<"A">>],maps:keys(Facts)),
    ?assertEqual([<<"A">>],maps:keys(maps:get(facts,Next))).
