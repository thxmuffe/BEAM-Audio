-module(ba_audio_feed_tests).
-include_lib("eunit/include/eunit.hrl").

keeps_one_input_when_all_other_routes_are_redundant_test() ->
    Inputs=maps:from_list([{C,C} || C <- lists:seq(1,32)]),
    {S,[]}=ba_audio_feed:inputs(Inputs,0,ba_audio_feed:new(1)),
    Rows=[copy(C,1,N) || N <- lists:seq(1,16),C <- lists:seq(2,32)],
    {Next,Actions}=ba_audio_feed:observe(Rows,1,S),
    ?assertEqual(1,maps:get(primary,Next)),
    ?assertEqual([{hold,C} || C <- lists:seq(2,32)],Actions),
    ?assertEqual({Next,[]},ba_audio_feed:observe(Rows,2,Next)).

alternating_winners_or_partial_coverage_do_not_hold_test() ->
    S=feed(),
    Mixed=[case N rem 2 of 0 -> copy(2,1,N);1 -> copy(1,2,N) end || N <- lists:seq(1,64)],
    Gaps=[copy(2,1,N) || N <- lists:seq(1,33,2)],
    Late=[(copy(2,1,N))#{first_timely := false} || N <- lists:seq(1,32)],
    lists:foreach(fun(Rows) -> ?assertMatch({_,[]},ba_audio_feed:observe(Rows,1,S)) end,[Mixed,Gaps,Late]).

probes_standby_before_holding_the_original_test() ->
    {S,[{hold,2}]}=ba_audio_feed:observe(run(2,1),1,feed()),
    ?assertEqual({S,[]},ba_audio_feed:probe(S,5000)),
    {Probe,[{resume,2}]}=ba_audio_feed:probe(S,5001),
    ?assertEqual(1,maps:get(primary,Probe)),
    {Switched,[{hold,1}]}=ba_audio_feed:observe(run(1,2),5002,Probe),
    ?assertEqual(2,maps:get(primary,Switched)).

primary_failure_resumes_the_surviving_standby_test() ->
    {S,[{hold,2}]}=ba_audio_feed:observe(run(2,1),1,feed()),
    {Next,[{resume,2}]}=ba_audio_feed:inputs(#{2 => 2},2,S),
    ?assertEqual(#{},maps:get(held,Next)),
    {Retry,[{resume,2}]}=ba_audio_feed:probe(Next,1002),
    {Done,[{resume,2}]}=ba_audio_feed:probe(Retry,2002),
    ?assertEqual({Done,[]},ba_audio_feed:probe(Done,3002)).

receiver_sends_hold_only_to_the_redundant_attempt_test() ->
    A=binary:copy(<<"A">>,64), B=binary:copy(<<"B">>,64), Key= <<"music">>,
    First=binary:copy(<<"C">>,32), Second=binary:copy(<<"D">>,32),
    Pub={A,Key,binary:copy(<<"E">>,32)},
    Inputs=#{1 => {A,Key,First},2 => {B,Key,Second}},
    Engine=spawn(fun() -> receive stop -> ok end end),
    true=register(ba_audio_engine,Engine),
    true=register(ba_gossip,self()),
    try
        S=#{offers => #{},sources => #{},subscriptions => #{}},
        {reply,ok,Configured}=ba_audio_receiver:handle_call({input_routes,Pub,1,Inputs},undefined,S),
        Event=#{event => <<"duplicate_observations">>,observations => run(2,1)},
        {noreply,_}=ba_audio_receiver:handle_info({ba_audio_engine,Engine,Event},Configured),
        receive {'$gen_cast',{direct,B,<<"flow:music">>,#{<<"attempt">> := Second,<<"held">> := true}}} -> ok
        after 0 -> error(hold_not_sent) end,
        receive {'$gen_cast',{direct,_,_,_}} -> error(extra_flow_command) after 0 -> ok end
    after
        unregister(ba_gossip),unregister(ba_audio_engine),Engine ! stop
    end.

flow_control_keeps_the_media_connection_and_checks_the_attempt_test() ->
    Peer=binary:copy(<<"A">>,64), Key= <<"music">>, Attempt=binary:copy(<<"B">>,32),
    Other=binary:copy(<<"C">>,32),
    S=#{offers => #{},sources => #{},subscriptions => #{},
        providers => #{{Peer,Key} => #{attempt => Attempt,media => self()}}},
    Flow=fun(A,Held,Rev) -> {stream_setup,Peer,Rev,{flow,Key,ba_stream_format:flow(A,Held)}} end,
    {noreply,S1}=ba_audio_receiver:handle_info(Flow(Other,true,1),S),
    receive {'$gen_cast',_} -> error(stale_attempt) after 0 -> ok end,
    {noreply,S2}=ba_audio_receiver:handle_info(Flow(Attempt,true,2),S1),
    receive {'$gen_cast',{flow,true}} -> ok after 0 -> error(hold_not_delivered) end,
    {noreply,S2}=ba_audio_receiver:handle_info(Flow(Attempt,false,1),S2),
    receive {'$gen_cast',_} -> error(stale_revision) after 0 -> ok end,
    Owner=self(),
    Source=spawn(fun() ->
        lists:foreach(fun(_) ->
            receive {'$gen_call',From,{stream,{add_peers,_,Routes}}} ->
                Owner ! {routes,Routes},gen_server:reply(From,ok)
            end
        end,[hold,resume])
    end),
    Session=#{role => provider,source => Source,conn => 42,path => direct},
    {noreply,Held}=ba_media_session:handle_cast({flow,true},Session),
    ?assertMatch(#{conn := 42,held := true},Held),
    receive {routes,[]} -> ok after 1000 -> error(not_held) end,
    {noreply,Resumed}=ba_media_session:handle_cast({flow,false},Held),
    ?assertMatch(#{conn := 42,held := false},Resumed),
    receive {routes,[42]} -> ok after 1000 -> error(not_resumed) end.

feed() ->
    {S,[]}=ba_audio_feed:inputs(#{1 => 1,2 => 2},0,ba_audio_feed:new(1)),S.
run(Other,First) -> [copy(Other,First,N) || N <- lists:seq(65528,65543)].
copy(Other,First,N) ->
    #{ssrc => 1,conn => Other,first_conn => First,sequence => N band 16#ffff,
      first_arrival_ns => N*4000000,first_timely => true,reason => <<"replay">>}.
