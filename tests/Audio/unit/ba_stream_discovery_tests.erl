%% Listener -> relay -> provider. Replay the actual direct casts between
%% stream hosts. Only membership, gossip transport and native inputs are fake.
-module(ba_stream_discovery_tests).
-include_lib("eunit/include/eunit.hrl").

relay_recovery_test() ->
    [A,B,C,R,L]=[binary:copy(<<X>>,64) || X <- "ABCDE"],
    Key= <<"music">>,Inc=swarm_hex:random(16),Pub={A,Key,Inc},
    Base=host(),
    Relay=Base#{self_id => R,contracts => #{{publish,L,Key} => #{}}},
    Listener=Base#{self_id => L},
    Session=spawn_link(fun() -> session([]) end),
    true=register(swarm_membership,Session),
    try
        true=register(swarm_gossip,self()),
        try
            {R1,L1,Old}=round_trip(Pub,B,Relay,Listener,1),
            Lost=event({media_fresh,self(),false},R1),
            ?assertEqual([],ba_stream_routing:source_path(Pub,Lost)),
            {_,L2,_}=round_trip(Pub,C,Lost,L1,3),
            %% A delayed old confirmation must not restore the lost route.
            Wire=ba_stream_format:wire(Key,Inc),
            ?assertEqual(L2,event({stream_setup,R,2,{feed,Wire,Old}},L2)),
            ?assertEqual([A,C,R],maps:get(R,maps:get(Pub,maps:get(peer_paths,L2))))
        after unregister(swarm_gossip) end
    after unregister(swarm_membership),Session ! stop end.

host() -> #{offers => #{},sources => #{},subscriptions => #{},providers => #{},queued => true}.

session(Peers) ->
    receive
        {peers,Next} -> session(Next);
        {'$gen_call',From,current} ->
            gen_server:reply(From,{ok,#{neighbours => Peers}}),session(Peers);
        stop -> ok
    end.

round_trip({Origin,Key,Inc}=Pub,P,#{self_id := R}=Relay,#{self_id := L}=Listener,Rev) ->
    Wire=ba_stream_format:wire(Key,Inc),Id=swarm_hex:random(16),
    swarm_membership ! {peers,[L,P]},
    Seek=ba_stream_format:seek(Origin,Inc,Id,0),
    Asked=event({stream_setup,L,Rev,{seek,Wire,Seek}},Relay),
    Busy=feed(L,Wire,Id,<<"capacity">>),
    Waiting=event({stream_setup,R,Rev,{feed,Wire,Busy}},Listener),
    ?assertNot(is_map_key(Pub,maps:get(confirmed_feeds,Waiting))),
    [Due]=swarm_route_search:deadlines(maps:get(discovery,Asked)),
    Sent=ba_stream_routing:send_due_seeks(Asked,Due),
    Topic= <<"seek:",Wire/binary>>,
    {Forward,Token}=receive
        {'$gen_cast',{direct,P,Topic,V,{_,Tag}}} -> {V,Tag}
    after 200 -> error(missing_forward) end,
    ?assertEqual(ba_stream_format:seek(Origin,Inc,Id,1),Forward),
    Ack=event({gossip_processed,Token,Due},Sent),
    Provider=input(P,Origin,Pub,true,(host())#{contracts => #{{publish,R,Key} => #{}},
        peer_paths => #{Pub => #{Origin => [Origin]}}}),
    _=event({stream_setup,R,Rev,{seek,Wire,Forward}},Provider),
    Upstream=feed(R,Wire,Id,<<"confirmed">>),
    Known=event({stream_setup,P,Rev,{feed,Wire,Upstream}},Ack),
    ?assertEqual([],ba_stream_routing:source_path(Pub,Known)),
    receive
        {'$gen_cast',{direct,L,_,_}} -> error(premature_confirmation)
    after 0 -> ok end,
    %% Simulate the builder opening the selected connection and the native
    %% worker reporting fresh input. A feed message alone cannot do either.
    Ready=event({media_fresh,self(),true},input(R,P,Pub,false,Known)),
    Downstream=feed(L,Wire,Id,<<"confirmed">>),
    ?assertEqual([Origin,P,R],maps:get(<<"path">>,Downstream)),
    Confirmed=event({stream_setup,R,Rev+1,{feed,Wire,Downstream}},Waiting),
    ?assertEqual([R],maps:get(Pub,maps:get(confirmed_feeds,Confirmed))),
    {Ready,Confirmed,Downstream}.

input(Self,Peer,{Origin,Key,Inc},Fresh,S) ->
    Wire=ba_stream_format:wire(Key,Inc),
    Sub=#{intent => #{device => Origin,source_key => Key,playing => false},
          upstream => Peer,incarnation => Inc,descriptor => #{},
          state => active,fresh => Fresh,media => self()},
    S#{self_id => Self,subscriptions := #{sub => Sub},
       route_inputs => #{self() => {1,1,{Peer,Wire,Inc},false}},active_inputs => #{1 => 1}}.

feed(To,Wire,Id,Status) ->
    Topic= <<"feed:",Wire/binary>>,
    receive
        {'$gen_cast',{direct,To,Topic,V}} ->
            ?assertMatch(#{<<"search">> := Id,<<"status">> := Status},V),V
    after 200 -> error({missing_feed,To,Status}) end.

event(Message,S) ->
    {noreply,Next}=ba_stream_host:handle_info(Message,S),Next.

busy_provider_test() ->
    Table=ets:new(swarm_gossip,[named_table,set]),
    true=register(swarm_gossip,self()),
    try
        ets:insert(Table,{load,erlang:monotonic_time(millisecond)+3000,#{lag => 0,queue => 1000}}),
        [A,B,C]=[binary:copy(<<X>>,64) || X <- "ABC"],
        Inc=swarm_hex:random(16),Id=swarm_hex:random(16),Key= <<"music">>,
        Wire=ba_stream_format:wire(Key,Inc),Listen=#{<<"attempt">> => Id,<<"incarnation">> => Inc},
        S=(host())#{contracts => #{{publish,C,Key} => #{}},
                    providers => #{{B,Wire} => #{attempt => Id,listen => Listen}}},
        ?assertEqual(S,ba_stream_builder:listened(B,Wire,Listen,S)),
        ?assertEqual(S,ba_stream_routing:sought(C,Wire,ba_stream_format:seek(A,Inc,Id,0),S)),
        feed(C,Wire,Id,<<"capacity">>),
        Next=ba_stream_builder:listened(C,Wire,Listen,S),
        ?assertEqual(maps:get(providers,S),maps:get(providers,Next)),
        Topic= <<"stream:",Wire/binary>>,
        receive {'$gen_cast',{direct,C,Topic,#{<<"refused">> := <<"capacity">>}}} -> ok
        after 200 -> error(no_refusal) end
    after unregister(swarm_gossip),ets:delete(Table) end.
