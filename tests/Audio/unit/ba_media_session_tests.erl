%% Make before break: a new ICE connection does not close the one carrying the
%% stream; that one closes once the new one connects, or when it fails.
-module(ba_media_session_tests).
-include_lib("eunit/include/eunit.hrl").

%% A stand-in engine (and capture) that answers every call and reports it.
fake(Test) ->
    spawn_link(fun Loop() ->
        receive
            {'$gen_call',From,Call} -> Test ! {call,Call},gen_server:reply(From,reply(Call)),Loop();
            stop -> ok
        end
    end).
reply({command,_}) -> {ok,#{}};
reply(_) -> ok.

calls() -> receive {call,C} -> [C|calls()] after 50 -> [] end.
commands() -> [C || {command,C} <- calls()].
ops(Op) -> [maps:get(conn,C) || #{op := O}=C <- commands(),O=:=Op].

provider() ->
    Fake=fake(self()),
    #{role => provider,peer => <<"PEER">>,engine => Fake,source => Fake,path => none,open => true,
        endpoint => #{<<"ice">> => <<"remote">>}}.

state(Conn,State) -> {ba_audio_engine,self(),#{event => <<"ice_state">>,conn => Conn,state => State,local => <<"host">>,remote => <<"host">>}}.

provider_does_not_wait_for_source_description_test() ->
    Parent=self(),
    Source=spawn(fun() ->
        receive {'$gen_call',From,{stream,describe}} ->
            Parent ! {describe_requested,From},
            receive release -> gen_server:reply(From,{error,capture_starting}) end
        end
    end),
    S=#{role => provider,source => Source,owner => self(),conn => 42,path => none,open => false},
    Event=fun(D) -> {ba_audio_engine,self(),#{event => <<"ice_description">>,conn => 42,description => D}} end,
    try
        {noreply,S1}=ba_media_session:handle_info(Event(<<"first">>),S),
        Tag=receive {describe_requested,{_,T}} -> T after 1000 -> error(no_request) end,
        {noreply,S2}=ba_media_session:handle_info(Event(<<"newest">>),S1),
        ?assertEqual(maps:get(description_request,S1),maps:get(description_request,S2)),
        ?assertEqual(<<"newest">>,maps:get(ice_local,S2)),
        Source ! release,
        %% Only this request's reply: a late one from another test is not it.
        receive {Tag,_}=Reply ->
            {noreply,S3}=ba_media_session:handle_info(Reply,S2),
            ?assertNot(maps:is_key(description_request,S3)),
            ?assertEqual(<<"newest">>,maps:get(ice_local,S3))
        after 1000 -> error(no_reply) end
    after exit(Source,kill) end.

candidate_update_keeps_the_existing_connection_test() ->
    S=(provider())#{conn => 42,path := direct},
    P=#{<<"kind">> => <<"signal.endpoint">>,<<"ice">> => <<"same credentials, more candidates">>},
    {noreply,Next}=ba_media_session:handle_cast({signal,P},S),
    ?assertMatch(#{conn := 42,path := direct,endpoint := P},Next),
    ?assertEqual([#{op => remote,conn => 42,description => maps:get(<<"ice">>,P)}],commands()).

restart_keeps_the_old_connection_until_the_new_one_connects_test() ->
    {noreply,S1}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},provider()),
    #{conn := First}=S1,
    {noreply,S2}=ba_media_session:handle_info(state(First,<<"connected">>),S1),
    _=calls(),
    %% The network changed: a second endpoint arrives for the same attempt.
    {noreply,S3}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},S2),
    #{conn := Second,old_conn := First}=S3,
    ?assertEqual([],ops(disconnect)),
    {noreply,S4}=ba_media_session:handle_info(state(Second,<<"connected">>),S3),
    Calls=calls(),
    %% The stream moves first, then the old connection closes.
    ?assertMatch([{stream,{add_peers,_,[Second]}},{command,#{op := disconnect}}|_],
        [C || C <- Calls,element(1,C)=:=stream orelse (element(1,C)=:=command andalso maps:get(op,element(2,C))=:=disconnect)]),
    ?assertEqual([First],[maps:get(conn,C) || {command,#{op := disconnect}=C} <- Calls]),
    ?assertNot(maps:is_key(old_conn,S4)).

a_failed_old_connection_closes_at_once_test() ->
    {noreply,S1}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},provider()),
    #{conn := First}=S1,
    {noreply,S2}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},S1),
    _=calls(),
    {noreply,S3}=ba_media_session:handle_info(state(First,<<"failed">>),S2),
    ?assertEqual([First],ops(disconnect)),
    ?assertNot(maps:is_key(old_conn,S3)),
    ?assert(maps:is_key(conn,S3)).

a_third_connection_closes_the_oldest_test() ->
    {noreply,S1}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},provider()),
    #{conn := First}=S1,
    {noreply,S2}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},S1),
    #{conn := Second}=S2,
    _=calls(),
    {noreply,S3}=ba_media_session:handle_cast({signal,#{<<"kind">> => <<"signal.endpoint">>}},S2),
    ?assertEqual([First],ops(disconnect)),
    ?assertMatch(#{old_conn := Second},S3).

forwarding_routes_follow_each_provider_test() ->
    Engine=fake(self()),Provider1=spawn(fun() -> receive stop -> ok end end),
    Provider2=spawn(fun() -> receive stop -> ok end end),
    S=#{role => receiver,owner => self(),open => true,engine => Engine,ssrc => 123,
        attempt => <<"receiver-attempt">>,forward_peers => #{}},
    {reply,ok,S1}=ba_media_session:handle_call({attach,Provider1},{self(),make_ref()},S),
    {reply,ok,S2}=ba_media_session:handle_call({attach,Provider2},{self(),make_ref()},S1),
    {reply,ok,S3}=ba_media_session:handle_call({stream,{add_peers,Provider1,[1]}},{Provider1,make_ref()},S2),
    {reply,ok,S4}=ba_media_session:handle_call({stream,{add_peers,Provider2,[2]}},{Provider2,make_ref()},S3),
    {reply,ok,S5}=ba_media_session:handle_call({stream,{add_peers,Provider1,[]}},{Provider1,make_ref()},S4),
    {reply,ok,S6}=ba_media_session:handle_call({stream,{add_peers,Provider1,[1]}},{Provider1,make_ref()},S5),
    %% A held downstream gets no stream, only the resends it asks for.
    {reply,ok,_}=ba_media_session:handle_call({stream,{add_peers,Provider2,[{standby,2}]}},{Provider2,make_ref()},S6),
    Routes=[{lists:sort(C),Standby} || #{op := forward_route,owner := <<"receiver-attempt">>,conns := C,standby := Standby} <- commands()],
    ?assertEqual([{[1],[]},{[1,2],[]},{[2],[]},{[1,2],[]},{[1],[2]}],Routes),
    Provider1 ! stop,Provider2 ! stop,Engine ! stop.

%% The listener's network changed: the new connection may use a relay at once,
%% and the old one stays until the new one connects.
network_change_offers_a_relay_at_once_test() ->
    Owned=[T || T <- [swarm_turn,swarm_turn_need],ets:whereis(T)=:=undefined],
    [ets:new(T,[named_table,public,set]) || T <- Owned],
    ok=swarm_reception_sup:turn(<<"test">>,[#{host => <<"turn.invalid">>,port => 3478,username => <<"u">>,
        password => <<"p">>,expires => erlang:system_time(second)+600}]),
    try
        S=(provider())#{role := receiver,conn => 42,interfaces => [gone]},
        {noreply,Next}=ba_media_session:handle_info(network_hint,S),
        #{conn := New,old_conn := 42}=Next,
        [#{op := connect,conn := New,turn := Turn}]=[C || #{op := connect}=C <- commands()],
        ?assertEqual([[<<"turn.invalid">>,3478,<<"u">>,<<"p">>]],Turn)
    after
        ets:delete(swarm_turn,<<"test">>),ets:delete(swarm_turn_need,<<"PEER">>),
        [ets:delete(T) || T <- Owned]
    end.

%% A lost connection leaves the received audio playing; the listener's stop does not.
lost_attempt_keeps_its_speaker_test() ->
    Engine=fake(self()),
    S=#{role => receiver,owner => self(),engine => Engine,ssrc => 7,open => true,attempt => <<"A">>},
    ok=ba_media_session:terminate({shutdown,ice_failed},S),
    ?assertEqual([],commands()),
    ?assert(receive {media_tail,7,<<"A">>} -> true after 0 -> false end),
    {stop,normal,Dropped}=ba_media_session:handle_cast(drop,S),
    ok=ba_media_session:terminate(normal,Dropped),
    ?assertMatch([#{op := stop_speaker,ssrc := 7,owner := <<"A">>}],commands()).
