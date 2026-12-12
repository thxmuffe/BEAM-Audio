-module(ba_audio_trace_tests).
-include_lib("eunit/include/eunit.hrl").

bounded_wire_and_chat_schema_test() ->
    W=ba_audio_trace:wire(#{reason => <<"missing_frames">>,stage => <<"speaker">>,count => 480,
        rate => 48000,ssrc => 42,position => 1000,session_us => 1234567,secret => <<"never publish">>}),
    ?assertNot(maps:is_key(<<"secret">>,W)),
    ?assertEqual(ok,ba_audio_trace:validate(W)),
    Text=ba_audio_trace:text(W),
    ?assertMatch({_,_},binary:match(Text,<<"10.0 ms of audio">>)),
    #{check := Check}=ba_gossip_record:topic(<<"chat:",(binary:copy(<<"1">>,32))/binary>>),
    ?assertEqual(ok,Check(#{<<"text">> => Text,<<"level">> => <<"trace">>,<<"trace">> => W})),
    ?assertException(error,_,ba_audio_trace:validate(W#{<<"payload">> => <<"no audio">>})).

native_deltas_do_not_repeat_test() ->
    true=register(ba_chat,self()),
    try
        Incident=#{count => 48,host_ns => 1,position => 192,value => 0,session_us => 1234},
        A=#{speakers => [#{ssrc => 42,rate => 48000,incidents => #{missing_frames => Incident}}]},
        State=ba_audio_trace:sample(A,#{}),
        receive {'$gen_cast',{trace,#{reason := <<"missing_frames">>,count := 48}}} -> ok after 100 -> ?assert(false) end,
        State=ba_audio_trace:sample(A,State),
        receive {'$gen_cast',{trace,_}} -> ?assert(false) after 0 -> ok end,
        B=#{speakers => [#{ssrc => 42,rate => 48000,incidents => #{missing_frames => Incident#{count := 80}}}]},
        _=ba_audio_trace:sample(B,State),
        receive {'$gen_cast',{trace,#{count := 32}}} -> ok after 100 -> ?assert(false) end
    after unregister(ba_chat) end.

trace_bursts_coalesce_without_losing_counts_test() ->
    Base=#{messages => [],debug => [],present => [],privileges => undefined},
    F=#{reason => <<"late_packet">>,stage => <<"speaker">>,ssrc => 42,count => 2},
    {noreply,A}=ba_chat:handle_cast({trace,F},Base),
    {noreply,B}=ba_chat:handle_cast({trace,F#{count := 3}},A),
    [W]=maps:values(maps:get(trace_pending,B)),
    ?assertEqual(5,maps:get(<<"count">>,W)),
    ?assertEqual(1,map_size(maps:get(trace_pending,B))).

command_error_keeps_engine_owner_alive_test() ->
    Port=make_ref(),Tag=make_ref(),
    S=#{port => Port,calls => #{1 => {caller,{self(),Tag}}}},
    Event=#{id => 1,event => <<"error">>,op => <<"start_speaker">>,error => <<"test refusal">>},
    {noreply,#{calls := Empty}}=ba_audio_engine:handle_info({Port,{data,term_to_binary(Event)}},S),
    ?assertEqual(#{},Empty),
    receive {Tag,{error,<<"test refusal">>}} -> ok after 100 -> ?assert(false) end.

distinct_stall_causes_are_preserved_test() ->
    S=#{messages => [],debug => []},
    {noreply,A}=ba_chat:handle_cast({trace,#{reason => <<"runtime_notice">>,description => <<"packet thread waited">>}},S),
    {noreply,B}=ba_chat:handle_cast({trace,#{reason => <<"runtime_notice">>,description => <<"Erlang scheduler waited">>}},A),
    ?assertEqual(2,map_size(maps:get(trace_pending,B))).
