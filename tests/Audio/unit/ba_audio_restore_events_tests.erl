-module(ba_audio_restore_events_tests).
-include_lib("eunit/include/eunit.hrl").
-export([status/0,resync/1]).
status() -> get(test_clock).
resync(Reason) -> put(test_resync,{Reason,erlang:monotonic_time(nanosecond)}),ok.
-define(ICE,<<"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\na=candidate:1 1 UDP 2122317823 192.168.1.5 40000 typ host\r\n">>).

%% An attempt starts only with a fresh clock, a local contract and the
%% Session the subscription belongs to. Without a Session runtime its media
%% worker cannot start, which shows here as transport_unavailable.
restore_requires_fresh_clock_and_local_contract_test() ->
    fixture(fun(S,Id) ->
        put(test_clock,#{state => synchronized,filter_ready => true,last_sync => 99,age_ns => 0}),
        {noreply,NoClock} = ba_stream_host:handle_info(reconcile,S),
        ?assertEqual(waiting_for_source,state(Id,NoClock)),?assertEqual(none,failure(Id,NoClock)),
        ?assertMatch({_,_},maps:get(timer,NoClock)),
        put(test_clock,#{state => synchronized,filter_ready => true,last_sync => 101,age_ns => 0}),
        {noreply,NoContract} = ba_stream_host:handle_info(reconcile,S#{contracts := #{}}),
        ?assertEqual(none,failure(Id,NoContract)),?assertEqual(undefined,maps:get(timer,NoContract)),
        {noreply,Suspended} = ba_stream_host:handle_info(reconcile,S#{suspended := true}),
        ?assertEqual(none,failure(Id,Suspended)),?assertEqual(undefined,maps:get(timer,Suspended)),
        {noreply,Awake} = ba_stream_host:handle_info({published_state,undefined,clock_ready,undefined},NoClock),
        {noreply,Tried} = ba_stream_host:handle_info(reconcile,Awake),
        ?assertEqual(searching,state(Id,Tried)),?assertEqual(none,failure(Id,Tried)),
        ?assert(is_binary(maps:get(attempt,maps:get(Id,maps:get(subscriptions,Tried)))))
    end).

resume_sets_the_fence_before_requesting_a_clock_read_test() ->
    fixture(fun(S,_) ->
        {reply,ok,Resumed}=ba_stream_host:handle_call(resume,undefined,S),
        {resume,ReadingAt}=get(test_resync),
        ?assert(maps:get(resume_after,Resumed)=<ReadingAt)
    end).

%% The listener sends its endpoint straight to the publisher, again every
%% second until answered; only the answer to the current attempt reaches the
%% media worker, and the same answer again changes nothing.
listener_sends_its_endpoint_until_answered_test() ->
    fixture(fun(S,Id) ->
        R=maps:get(Id,maps:get(subscriptions,S)),Peer=maps:get(device,maps:get(intent,R)),
        Attempt=binary:copy(<<"A">>,32),Inc=binary:copy(<<"E">>,32),Test=self(),
        Media=spawn_link(fun Loop() -> receive {'$gen_cast',M} -> Test ! {media,M},Loop();stop -> ok end end),
        Open=S#{subscriptions := #{Id => R#{state := opening,media := Media,attempt => Attempt,incarnation => Inc,
            source => <<"music">>,descriptor => #{},source_paused => false}}},
        Public=binary:encode_hex(crypto:strong_rand_bytes(32)),
        {noreply,Sent}=ba_stream_host:handle_info({media_signal,Media,#{<<"kind">> => <<"signal.endpoint">>,
            <<"public">> => Public,<<"ice">> => ?ICE}},Open),
        {Peer,<<"listen:music@",Inc/binary>>,#{<<"attempt">> := Attempt,<<"incarnation">> := Inc,<<"public">> := Public}=Listen}=sent(),
        %% Unanswered after a second: the same endpoint again.
        Due=Sent#{subscriptions := maps:map(fun(_,X) -> X#{resend_at := erlang:monotonic_time(millisecond)-1} end,maps:get(subscriptions,Sent))},
        {noreply,Armed}=ba_stream_host:handle_info(reconcile,Sent),
        {DueRef,_}=maps:get(timer,Armed),
        {noreply,Repeated}=ba_stream_host:handle_info({timeout,DueRef,work},Due#{timer => maps:get(timer,Armed)}),
        ?assertEqual({Peer,<<"listen:music@",Inc/binary>>,Listen},sent()),
        Answer=ba_stream_format:answer(Attempt,stream_message()),
        {noreply,Answered}=ba_stream_host:handle_info({stream_setup,Peer,1,{stream,<<"music@",Inc/binary>>,Answer}},Repeated),
        receive {media,{signal,#{<<"kind">> := <<"signal.stream">>,<<"ice">> := Sdp}}} ->
            ?assertNotEqual(nomatch,binary:match(Sdp,<<"192.168.1.5 40000 typ host">>))
        after 1000 -> error(no_signal) end,
        %% Answered: no more resends; the publisher's repeat changes nothing.
        {RetryRef,_}=maps:get(timer,Answered),
        {noreply,Settled}=ba_stream_host:handle_info(reconcile,Answered),
        ?assertEqual(undefined,maps:get(timer,Settled)),
        ?assertEqual({noreply,Settled},ba_stream_host:handle_info({timeout,RetryRef,work},Settled)),
        ?assertEqual(none,sent()),
        {noreply,_}=ba_stream_host:handle_info({stream_setup,Peer,2,{stream,<<"music@",Inc/binary>>,Answer}},Answered),
        receive {media,_} -> error(repeat_forwarded) after 50 -> ok end,
        %% An older message, or an answer to another attempt, is not taken.
        {noreply,_}=ba_stream_host:handle_info({stream_setup,Peer,1,{stream,<<"music@",Inc/binary>>,Answer}},Answered),
        Old=ba_stream_format:answer(binary:copy(<<"B">>,32),stream_message()),
        {noreply,Stale}=ba_stream_host:handle_info({stream_setup,Peer,3,{stream,<<"music@",Inc/binary>>,Old}},Answered),
        receive {media,_} -> error(stale_answer_forwarded) after 50 -> ok end,
        ?assertMatch(#{counts := #{stale_media_signal := 1}},swarm_diagnostics:view(Stale)),
        unlink(Media),Media ! stop
    end).

%% A publisher refuses an attempt it cannot serve, answering that attempt,
%% and a listener's null stops nothing it does not have. An attempt it closed
%% is answered closed again if its endpoint comes again.
publisher_refuses_what_it_cannot_serve_test() ->
    fixture(fun(S,_) ->
        Peer=binary:copy(<<"B">>,64),Attempt=binary:copy(<<"A">>,32),
        Listen=ba_stream_format:listen(binary:copy(<<"E">>,32),Attempt,binary:encode_hex(crypto:strong_rand_bytes(32)),?ICE),
        {noreply,_}=ba_stream_host:handle_info({stream_setup,Peer,1,{listen,<<"music">>,Listen}},S),
        ?assertEqual({Peer,<<"stream:music">>,#{<<"attempt">> => Attempt,<<"refused">> => <<"unavailable">>}},sent()),
        {noreply,Same}=ba_stream_host:handle_info({stream_setup,Peer,2,{listen,<<"music">>,null}},S),
        ?assertEqual(maps:get(providers,S),maps:get(providers,Same)),
        ?assertEqual(none,sent()),
        Closed=S#{closed => #{{Peer,<<"music">>} => Attempt}},
        {noreply,_}=ba_stream_host:handle_info({stream_setup,Peer,3,{listen,<<"music">>,Listen}},Closed),
        ?assertEqual({Peer,<<"stream:music">>,#{<<"attempt">> => Attempt,<<"refused">> => <<"closed">>}},sent())
    end).

network_hints_preserve_clock_acquisition_and_live_media_test() ->
    fixture(fun(S,Id) ->
        R=maps:get(Id,maps:get(subscriptions,S)),
        Media=spawn(fun() -> receive stop -> ok end end),
        try
            lists:foreach(fun(State) ->
                Clock=#{state => State,filter_ready => State=:=synchronized,filter_sample_count => 14,last_sync => 101,age_ns => 0},
                put(test_clock,Clock),erase(test_resync),
                Live=R#{media := Media,state := active,mix_ready => true},
                Before=S#{subscriptions := #{Id => Live},providers => #{}},
                After=lists:foldl(fun(_,Acc) ->
                    {noreply,Next}=ba_stream_host:handle_info({published_state,undefined,network_changed,undefined},Acc),Next
                end,Before,lists:seq(1,3)),
                ?assertEqual(Clock,status()),?assertEqual(undefined,get(test_resync)),
                ?assertEqual(Before,After),
                ?assert(is_process_alive(Media)),?assertEqual(none,sent())
            end,[acquiring,synchronized])
        after
            Media ! stop,erase(test_clock),erase(test_resync)
        end
    end).

%% A real process with no subscriptions or sources reports initial activity
%% once and doesn't wake every 250 ms.
idle_receiver_has_no_periodic_wakeup_test() ->
    %% The receiver reads this Device's identity: give the test its own seed.
    OldSeed=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$A)),
    {ok,Graph}=swarm_local_graph:start_link(),
    %% The host subscribes to clock_ready at start, as on a Device.
    Pg=case pg:start(swarm_published_state) of {ok,P} -> P;{error,{already_started,_}} -> undefined end,
    try idle_receiver_wakeups()
    after
        unlink(Graph),exit(Graph,shutdown),[gen_server:stop(Pg) || is_pid(Pg)],
        case OldSeed of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",OldSeed) end
    end.
idle_receiver_wakeups() ->
    Parent=self(),
    Response=spawn(fun Loop() -> receive {'$gen_cast',{activity,_,_,_,_}=Msg} -> Parent ! Msg,Loop() end end),
    true=register(ba_response_time,Response),
    {ok,Receiver}=gen_server:start(ba_stream_host,[],[]),
    try
        receive {activity,Receiver,[],[],false} -> ok after 1000 -> error(no_activity) end,
        ?assertEqual(undefined,maps:get(timer,sys:get_state(Receiver))),
        1=erlang:trace(Receiver,true,['receive']),
        receive
            {trace,Receiver,'receive',Message} -> error({idle_wakeup,Message});
            {activity,Receiver,_,_,_} -> error(repeated_activity)
        after 600 -> ok
        end
    after
        gen_server:stop(Receiver),unregister(ba_response_time),exit(Response,kill)
    end.

%% Apply identical intent to a replacement engine; suspend drops the hold.
engine_ready_reapplies_output_hold_test() ->
    fixture(fun(S,Id) ->
        Parent=self(),
        Stub=fun Loop() ->
            receive {'$gen_call',From,{command,Cmd}} ->
                Parent ! {hold,self(),Cmd},gen_server:reply(From,{ok,#{}}),Loop()
            end
        end,
        A=spawn(Stub),B=spawn(Stub),true=register(ba_audio_engine,A),
        R=maps:get(Id,maps:get(subscriptions,S)),I=maps:get(intent,R),
        Playing=S#{subscriptions := #{Id => R#{intent := I#{playing := true}}},contracts := #{}},
        try
            {noreply,Held}=ba_stream_host:handle_info(reconcile,Playing),hold(A,true),
            unregister(ba_audio_engine),true=register(ba_audio_engine,B),
            {noreply,Awake}=ba_stream_host:handle_info(payload_ready,Held),
            {noreply,Reapplied}=ba_stream_host:handle_info(reconcile,Awake),hold(B,true),
            {reply,ok,Suspended}=ba_stream_host:handle_call(suspend,undefined,Reapplied),
            {noreply,_}=ba_stream_host:handle_info(reconcile,Suspended),hold(B,false)
        after unregister(ba_audio_engine),exit(A,kill),exit(B,kill) end
    end).

hold(Pid,Hold) ->
    receive {hold,Pid,#{op := hold_output,hold := Hold}} -> ok after 1000 -> error({no_hold,Hold}) end.

stream_message() ->
    #{<<"kind">> => <<"signal.stream">>,<<"public">> => binary:encode_hex(crypto:strong_rand_bytes(32)),
      <<"wrapped">> => binary:encode_hex(crypto:strong_rand_bytes(46)),<<"ssrc">> => 7,<<"rate">> => 48000,
      <<"position">> => 480000,<<"packet_index">> => 65540,<<"ice">> => ?ICE}.
state(Id,S) -> maps:get(state,maps:get(Id,maps:get(subscriptions,S))).
failure(Id,S) -> maps:get(error,maps:get(Id,maps:get(subscriptions,S)),none).
%% What this Device sent straight to another through swarm_gossip (a stand-in).
sent() -> receive {sent,Subject,Topic,Value} -> {Subject,Topic,Value} after 50 -> none end.

fixture(Fun) ->
    I = ba_subscription_tests:intent(<<"music">>),Id = maps:get(id,I),Peer = maps:get(device,I),
    Parent = self(),
    Gossip = spawn(fun Loop() -> receive {'$gen_cast',{direct,Subject,Topic,Value}} -> Parent ! {sent,Subject,Topic,Value},Loop();_ -> Loop() end end),
    true = register(swarm_gossip,Gossip),
    Session = spawn(fun Loop() -> receive {'$gen_call',From,current} ->
        gen_server:reply(From,{ok,#{session => maps:get(session,I),neighbours => [Peer]}}),Loop() end end),
    true = register(swarm_membership,Session),
    Old = application:get_env(ba_device,audio_clock_adapter),application:set_env(ba_device,audio_clock_adapter,?MODULE),
    R = #{intent => I,state => waiting_for_source,media => undefined,retry_at => erlang:monotonic_time(millisecond)-1,packets => 0},
    D = #{sample_rate => 48000,channel_count => 2,clock => <<"test">>},
    %% Any existing file stands in for the engine executable.
    OldPort = os:getenv("BA_AUDIO_ENGINE"),os:putenv("BA_AUDIO_ENGINE",code:which(?MODULE)),
    S = #{subscriptions => #{Id => R},offers => #{{Peer,<<"music">>} => #{incarnation => binary:copy(<<"E">>,32),paused => false,profiles => #{channel => D}}},
        contracts => #{{subscribe,Peer,<<"music">>} => #{id => binary:copy(<<"C">>,32),revision => 1}},
        suspended => false,resume_after => 100,sources => #{},providers => #{},
        publications => #{},lapses => #{},rejected => 0},
    try Fun(S,Id) after
        erase(test_resync),erase(test_clock),flush_wakeups(),
        [begin exit(P,kill),unregister_if_present(N) end || {N,P} <- [{swarm_gossip,Gossip},{swarm_membership,Session}]],
        case OldPort of false -> os:unsetenv("BA_AUDIO_ENGINE");_ -> os:putenv("BA_AUDIO_ENGINE",OldPort) end,
        case Old of undefined -> application:unset_env(ba_device,audio_clock_adapter);{ok,V} -> application:set_env(ba_device,audio_clock_adapter,V) end
    end.
%% A just-killed owner may drop its name between a check and the unregister.
unregister_if_present(Name) -> try unregister(Name) catch error:badarg -> ok end.

flush_wakeups() ->
    receive reconcile -> flush_wakeups();{timeout,_,work} -> flush_wakeups() after 0 -> ok end.
