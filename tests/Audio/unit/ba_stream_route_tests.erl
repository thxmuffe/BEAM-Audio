-module(ba_stream_route_tests).
-include_lib("eunit/include/eunit.hrl").

keeps_one_input_when_all_other_routes_are_redundant_test() ->
    Inputs=maps:from_list([{C,C} || C <- lists:seq(1,32)]),
    {S,[]}=ba_stream_route:inputs(Inputs,0,ba_stream_route:new(1)),
    Rows=[copy(C,1,N) || N <- lists:seq(1,16),C <- lists:seq(2,32)],
    {Next,Actions}=ba_stream_route:observe(Rows,1,S),
    ?assertEqual(1,maps:get(primary,Next)),
    ?assertEqual([{hold,C} || C <- lists:seq(2,32)],Actions),
    ?assertEqual({Next,[]},ba_stream_route:observe(Rows,2,Next)).

alternating_winners_or_partial_coverage_do_not_hold_test() ->
    S=feed(),
    Mixed=[case N rem 2 of 0 -> copy(2,1,N);1 -> copy(1,2,N) end || N <- lists:seq(1,64)],
    Gaps=[copy(2,1,N) || N <- lists:seq(1,33,2)],
    Late=[(copy(2,1,N))#{first_timely := false} || N <- lists:seq(1,32)],
    lists:foreach(fun(Rows) -> ?assertMatch({_,[]},ba_stream_route:observe(Rows,1,S)) end,[Mixed,Gaps,Late]).

probes_standby_before_holding_the_original_test() ->
    {S,[{hold,2}]}=ba_stream_route:observe(run(2,1),1,feed()),
    ?assertEqual({S,[]},ba_stream_route:probe(S,5000)),
    {Probe,[{resume,2}]}=ba_stream_route:probe(S,5001),
    ?assertEqual(1,maps:get(primary,Probe)),
    {Switched,[{hold,1}]}=ba_stream_route:observe(run(1,2),5002,Probe),
    ?assertEqual(2,maps:get(primary,Switched)).

primary_failure_resumes_the_surviving_standby_test() ->
    {S,[{hold,2}]}=ba_stream_route:observe(run(2,1),1,feed()),
    {Next,[{resume,2}]}=ba_stream_route:inputs(#{2 => 2},2,S),
    ?assertEqual(#{},maps:get(held,Next)),
    {Retry,[{resume,2}]}=ba_stream_route:probe(Next,1002),
    {Done,[{resume,2}]}=ba_stream_route:probe(Retry,2002),
    ?assertEqual({Done,[]},ba_stream_route:probe(Done,3002)).

%% The same 150 ms policy and 4 ms packet spacing as the five-Device run.
shared_gap_waits_only_for_the_remaining_budget_test() ->
    A=primary(1,1000),B=primary(2,1004),
    ?assertEqual({wait,60},decision(A,1060,[A,B])),
    ?assertEqual({wait,20},decision(A,1100,[A,B])),
    ?assertEqual(keep,decision(A,1120,[primary(1,1116),B])),
    ?assertEqual(switch,decision(A,1120,[A,B])),
    ?assertEqual({wait,100},decision(A,1200,[A#{stall_after_ns := 200000000,delay_ms := 500},B])).

isolated_failure_and_stale_reports_test() ->
    A=primary(1,1000),
    ?assertEqual(switch,decision(A,1060,[A])),
    ?assertEqual(switch,decision(A,1060,[A,primary(2,1056),primary(3,700)])),
    ?assertEqual(switch,decision(A,3000,[A#{stall_after_ns := 0},primary(2,1000)])),
    ?assertEqual(keep,decision(A,1060,[])),
    ?assertEqual(keep,decision(A,1060,[A#{conn := 99}])),
    ?assertEqual(keep,decision(A,1060,[primary(1,1056)])).

primary(Id,AtMs) ->
    #{ssrc => Id,conn => Id,primary_progress_ns => AtMs*1000000,
      delay_ms => 150,stall_after_ns => 60000000}.

decision(Event,NowMs,Rows) ->
    ba_stream_routing:stall_decision(Event,#{host_ns => NowMs*1000000,primaries => Rows}).

recovered_primary_keeps_its_route_after_shared_gap_test() ->
    %% A late reply left by an earlier test looks like the engine's.
    (fun Flush() -> receive _ -> Flush() after 0 -> ok end end)(),
    A=primary(1,1000),B=primary(2,1004),
    Engine=spawn(fun() ->
        lists:foreach(fun(Snapshot) ->
            receive {'$gen_call',From,{command,#{op := primary_progress}}} ->
                gen_server:reply(From,{ok,Snapshot})
            end
        end,[#{host_ns => 1060000000,primaries => [A,B]},
             #{host_ns => 1120000000,primaries => [primary(1,1116),B]}]),
        receive stop -> ok end
    end),
    true=register(ba_audio_engine,Engine),
    try
        {Feed,[]}=ba_stream_route:standby_inputs(#{1 => primary,2 => backup},#{2 => 10},10,ba_stream_route:new(1)),
        S=#{feeds => #{{stream,1} => Feed},offers => #{},sources => #{},subscriptions => #{}},
        Event={ba_audio_engine,Engine,A#{event => <<"input_stalled">>}},
        {noreply,Pending}=ba_stream_host:handle_info(Event,S),
        %% Only the engine's replies and the recheck: an earlier test's late
        %% messages may still arrive in this shared test process.
        Final=lists:foldl(fun(_,State) ->
            receive
                {[alias|_],_}=Reply -> {noreply,Next}=ba_stream_host:handle_info(Reply,State),Next;
                {recheck_stall,_,_}=Recheck -> {noreply,Next}=ba_stream_host:handle_info(Recheck,State),Next
            after 1000 -> error(missing_stall_reply)
            end
        end,Pending,[first_reply,recheck,second_reply]),
        ?assertEqual(S#{route_decisions => #{deferred => 1,kept => 1}},Final)
    after
        unregister(ba_audio_engine),Engine ! stop
    end.

managed_standby_stays_held_until_primary_stalls_test() ->
    {Ready,[]}=ba_stream_route:standby_inputs(#{1 => primary,2 => backup},#{2 => 10},10,ba_stream_route:new(1)),
    ?assertEqual({Ready,[]},ba_stream_route:probe(Ready,6000)),
    {Switched,[{resume,backup},{hold,primary}]}=ba_stream_route:stalled(1,6001,Ready),
    ?assertMatch(#{primary := 2,held := #{1 := 6001}},Switched),
    ?assertEqual({Switched,[]},ba_stream_route:stalled(2,6001,Switched)),
    {Replaced,[]}=ba_stream_route:standby_inputs(#{3 => primary,4 => backup},#{4 => 7000},7000,Switched),
    ?assertMatch(#{primary := 4,held := #{3 := 6001}},Replaced).

starved_feed_plays_the_first_new_route_test() ->
    {Ready,[]}=ba_stream_route:standby_inputs(#{1 => primary,2 => backup},#{2 => 10},10,ba_stream_route:new(1)),
    {Switched,_}=ba_stream_route:stalled(1,100,Ready),
    Starved=ba_stream_route:starved(Switched),
    %% The silent standby is dropped, then a new one opens held.
    {Alone,[]}=ba_stream_route:standby_inputs(#{2 => backup},#{},200,Starved),
    ?assertMatch(#{primary := 2},Alone),
    {Taken,Actions}=ba_stream_route:standby_inputs(#{2 => backup,3 => third},#{3 => 300},300,Alone),
    ?assertEqual([{resume,third},{hold,backup}],Actions),
    ?assertMatch(#{primary := 3,held := #{2 := 300}},Taken),
    ?assertNot(maps:is_key(starved,Taken)).

managed_standby_resumes_immediately_when_primary_disconnects_test() ->
    {Ready,[]}=ba_stream_route:standby_inputs(#{1 => primary,2 => backup},#{2 => 10},10,ba_stream_route:new(1)),
    {Switched,[{resume,backup}]}=ba_stream_route:standby_inputs(#{2 => backup},#{2 => 20},20,Ready),
    ?assertMatch(#{primary := 2,held := #{}},Switched).

receiver_sends_hold_only_to_the_redundant_attempt_test() ->
    A=binary:copy(<<"A">>,64), B=binary:copy(<<"B">>,64), Key= <<"music">>,
    First=binary:copy(<<"C">>,32), Second=binary:copy(<<"D">>,32),
    Pub={A,Key,binary:copy(<<"E">>,32)},
    Inputs=#{1 => {A,Key,First},2 => {B,Key,Second}},
    Engine=spawn(fun() -> receive stop -> ok end end),
    true=register(ba_audio_engine,Engine),
    true=register(swarm_gossip,self()),
    try
        S=#{offers => #{},sources => #{},subscriptions => #{}},
        {reply,ok,Configured}=ba_stream_host:handle_call({input_routes,Pub,1,Inputs},undefined,S),
        Event=#{event => <<"duplicate_observations">>,observations => run(2,1)},
        {noreply,_}=ba_stream_host:handle_info({ba_audio_engine,Engine,Event},Configured),
        receive {'$gen_cast',{direct,B,<<"observation:music">>,#{<<"attempt">> := Second,<<"observation">> := <<"duplicate">>}}} -> ok
        after 0 -> error(hold_not_sent) end,
        receive {'$gen_cast',{direct,_,_,_}} -> error(extra_flow_command) after 0 -> ok end
    after
        unregister(swarm_gossip),unregister(ba_audio_engine),Engine ! stop
    end.

connected_workers_register_by_stream_and_resume_after_failure_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),Key= <<"music">>,
    Attempt1=binary:copy(<<"C">>,32),Attempt2=binary:copy(<<"D">>,32),Inc=binary:copy(<<"I">>,32),
    Topic= <<"observation:music@",Inc/binary>>,
    Worker1=spawn(fun() -> receive stop -> ok end end),
    Worker2=spawn(fun() -> receive stop -> ok end end),
    Engine=spawn(fun() -> receive stop -> ok end end),
    true=register(ba_audio_engine,Engine),true=register(swarm_gossip,self()),
    try
        Subs=#{one => #{intent => #{device => A,source_key => Key},incarnation => Inc,attempt => Attempt1,media => Worker1},
               two => #{intent => #{device => B,source_key => Key},incarnation => Inc,attempt => Attempt2,media => Worker2}},
        S=#{offers => #{},sources => #{},subscriptions => Subs,providers => #{}},
        {noreply,S1}=ba_stream_host:handle_info({media_input,Worker1,1,1,A},S),
        {noreply,S2}=ba_stream_host:handle_info({media_input,Worker2,1,2,B},S1),
        {noreply,S3}=ba_stream_host:handle_info({ba_audio_engine,Engine,#{event => <<"duplicate_observations">>,observations => run(2,1)}},S2),
        receive {'$gen_cast',{direct,B,Topic,#{<<"attempt">> := Attempt2,<<"observation">> := <<"duplicate">>}}} -> ok
        after 0 -> error(hold_not_sent) end,
        {noreply,_}=ba_stream_host:handle_info({media_input_closed,Worker1},S3),
        receive {'$gen_cast',{direct,B,Topic,#{<<"attempt">> := Attempt2,<<"observation">> := <<"needed">>}}} -> ok
        after 0 -> error(resume_not_sent) end
    after
        unregister(swarm_gossip),unregister(ba_audio_engine),
        Worker1 ! stop,Worker2 ! stop,Engine ! stop
    end.

flow_control_keeps_the_media_connection_and_checks_the_attempt_test() ->
    Peer=binary:copy(<<"A">>,64), Key= <<"music">>, Attempt=binary:copy(<<"B">>,32),
    Other=binary:copy(<<"C">>,32),
    Wire=ba_stream_format:wire(Key,binary:copy(<<"I">>,32)),
    S=#{offers => #{},sources => #{},subscriptions => #{},
        providers => #{{Peer,Wire} => #{attempt => Attempt,media => self()}}},
    Flow=fun(A,Held,Rev) -> {stream_setup,Peer,Rev,{flow,Wire,ba_stream_format:flow(A,Held)}} end,
    {noreply,S1}=ba_stream_host:handle_info(Flow(Other,true,1),S),
    receive {'$gen_cast',_} -> error(stale_attempt) after 0 -> ok end,
    {noreply,S2}=ba_stream_host:handle_info(Flow(Attempt,true,2),S1),
    receive {'$gen_cast',{flow,true}} -> ok after 0 -> error(hold_not_delivered) end,
    {noreply,S2}=ba_stream_host:handle_info(Flow(Attempt,false,1),S2),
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
    {noreply,Held}=ba_media_session:handle_cast({observation,duplicate},Session),
    ?assertMatch(#{conn := 42,held := true},Held),
    %% Held: no stream on the connection, only the resends the listener asks for.
    receive {routes,[{standby,42}]} -> ok after 1000 -> error(not_held) end,
    {noreply,Resumed}=ba_media_session:handle_cast({observation,needed},Held),
    ?assertMatch(#{conn := 42,held := false},Resumed),
    receive {routes,[42]} -> ok after 1000 -> error(not_resumed) end.

observation_is_delivered_only_to_the_matching_attempt_test() ->
    Peer=binary:copy(<<"A">>,64),Key= <<"music">>,Attempt=binary:copy(<<"B">>,32),
    Providers=#{{Peer,Key} => #{attempt => Attempt,media => self()}},
    ba_stream_routing:received_observation(Peer,Key,ba_stream_format:observation(Attempt,duplicate),Providers),
    receive {'$gen_cast',{observation,duplicate}} -> ok after 0 -> error(observation_not_delivered) end,
    ba_stream_routing:received_observation(Peer,Key,ba_stream_format:observation(binary:copy(<<"C">>,32),needed),Providers),
    receive {'$gen_cast',_} -> error(stale_attempt) after 0 -> ok end.

feed() ->
    {S,[]}=ba_stream_route:inputs(#{1 => 1,2 => 2},0,ba_stream_route:new(1)),S.
run(Other,First) -> [copy(Other,First,N) || N <- lists:seq(65528,65543)].
copy(Other,First,N) ->
    #{ssrc => 1,conn => Other,first_conn => First,sequence => N band 16#ffff,
      first_arrival_ns => N*4000000,first_timely => true,reason => <<"replay">>}.

routing_without_optimizer_test() ->
    Key=stream_routing_optimizer,
    Previous=application:get_env(ba_device,Key),
    application:set_env(ba_device,Key,false),
    try
        S=feed(),
        ?assertEqual({S,[]},ba_stream_route:observe(run(2,1),1,S)),
        {Active,[]}=ba_stream_route:standby_inputs(#{1=>primary,2=>backup},#{2=>10},10,ba_stream_route:new(1)),
        {Switched,[{resume,backup},{hold,primary}]}=ba_stream_route:stalled(1,11,Active),
        ?assertEqual(2,maps:get(primary,Switched)),
        ?assertMatch({_,[{resume,backup}]},ba_stream_route:probe(Switched,12))
    after
        case Previous of
            undefined -> application:unset_env(ba_device,Key);
            {ok,Value} -> application:set_env(ba_device,Key,Value)
        end
    end.

preferred_provider_must_deliver_test() ->
    Inputs=#{1 => {a,key,one},2 => {b,key,two}},
    Rank=fun(a) -> 2; (b) -> 0 end,
    {Ready,[]}=ba_stream_route:standby_inputs(Inputs,#{2 => 10},10,ba_stream_route:new(1)),
    {Watching,[]}=ba_stream_route:prefer(Ready,10,Rank),
    {Trial,[{resume,{b,key,two}}]}=ba_stream_route:prefer(Watching,5010,Rank),
    ?assertEqual(1,maps:get(primary,Trial)),
    {Kept,[{hold,{b,key,two}}]}=ba_stream_route:prefer(Trial,7010,Rank),
    ?assertEqual(1,maps:get(primary,Kept)),
    {_,[]}=ba_stream_route:prefer(Kept,8010,Rank),
    {Switched,[{resume,{b,key,two}},{hold,{a,key,one}}]}=ba_stream_route:observe(run(1,2),5100,Trial),
    ?assertEqual(2,maps:get(primary,Switched)),
    {Recovered,_}=ba_stream_route:stalled(1,5100,Trial),
    ?assertNot(maps:is_key(trial,Recovered)).

local_provider_need_only_keep_up_test() ->
    Inputs=#{1 => {a,key,one},2 => {b,key,two}},
    Rank=fun(a) -> 1; (b) -> 0 end,
    {Ready,[]}=ba_stream_route:standby_inputs(Inputs,#{2 => 10},10,ba_stream_route:new(1)),
    {Watching,[]}=ba_stream_route:prefer(Ready,10,Rank),
    {Trial,_}=ba_stream_route:prefer(Watching,5010,Rank),
    Copies=fun(LateNs) ->
        [#{ssrc => 1,conn => 2,first_conn => 1,sequence => N,first_timely => true,reason => <<"replay">>,
           first_arrival_ns => N*20000000,arrival_ns => N*20000000+LateNs} || N <- lists:seq(1,16)]
    end,
    {Slow,[]}=ba_stream_route:observe(Copies(80000000),5100,Trial),
    ?assertEqual(1,maps:get(primary,Slow)),
    {Switched,[{resume,{b,key,two}},{hold,{a,key,one}}]}=ba_stream_route:observe(Copies(3000000),5100,Trial),
    ?assertEqual(2,maps:get(primary,Switched)).

local_source_is_taken_in_one_direction_test() ->
    Rank=fun(<<"far",_/binary>>) -> 1;(_) -> 0 end,
    Source=fun(Self,Connected,Candidates) ->
        ba_stream_routing:local_source(Self,<<"origin">>,Connected,Candidates,Rank)
    end,
    ?assertEqual(<<"a">>,Source(<<"b">>,[<<"far1">>],[<<"far2">>,<<"a">>])),
    ?assertEqual(none,Source(<<"a">>,[<<"far1">>],[<<"b">>])),
    ?assertEqual(<<"origin">>,Source(<<"a">>,[<<"far1">>],[<<"origin">>])),
    ?assertEqual(none,Source(<<"b">>,[<<"c">>],[<<"a">>])).

healthy_local_first_test() ->
    G=ets:new(swarm_gossip,[named_table,set]),
    D=ets:new(swarm_direct_path,[named_table,set]),
    try
        ets:insert(D,{{route,b},local,erlang:monotonic_time(millisecond)}),
        ?assertEqual(direct,swarm_direct_path:route(b)),
        Rank=fun() -> ba_stream_routing:prioritize(sub,[a,b,c],#{}) end,
        ?assertEqual([b,a,c],Rank()),
        swarm_neighbour_health:observe(b,timeout),
        ?assertEqual([b,a,c],Rank()),
        swarm_neighbour_health:observe(b,timeout),
        ?assertEqual([a,c,b],Rank()),
        swarm_neighbour_health:observe(b,12),
        ?assertEqual([b,a,c],Rank()),
        ets:insert(G,{{b,b,<<"rating">>},#{received_ms => erlang:monotonic_time(millisecond),value => ba_rating:wire(#{delay => unknown,availability => busy})}}),
        ?assertEqual([a,c,b],Rank())
    after ets:delete(G),ets:delete(D) end.
