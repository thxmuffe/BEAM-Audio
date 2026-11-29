-module(ba_audio_restore_events_tests).
-include_lib("eunit/include/eunit.hrl").
-export([status/0,resync/1]).
status() -> get(test_clock).
resync(Reason) -> put(test_resync,Reason),ok.
-define(ICE,<<"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\na=candidate:1 1 UDP 2122317823 192.168.1.5 40000 typ host\r\n">>).

%% An attempt starts only with a fresh clock, a local contract and the
%% Session the subscription belongs to. Without a Session runtime its media
%% worker cannot start, which shows here as transport_unavailable.
restore_requires_fresh_clock_and_local_contract_test() ->
    fixture(fun(S,Id) ->
        put(test_clock,#{state => synchronized,filter_ready => true,last_sync => 99,age_ns => 0}),
        {noreply,NoClock} = ba_audio_receiver:handle_info(tick,S),
        ?assertEqual(waiting_for_source,state(Id,NoClock)),?assertEqual(none,failure(Id,NoClock)),
        put(test_clock,#{state => synchronized,filter_ready => true,last_sync => 101,age_ns => 0}),
        {noreply,NoContract} = ba_audio_receiver:handle_info(tick,S#{contracts := #{}}),
        ?assertEqual(none,failure(Id,NoContract)),
        {noreply,Suspended} = ba_audio_receiver:handle_info(tick,S#{suspended := true}),
        ?assertEqual(none,failure(Id,Suspended)),
        {noreply,Tried} = ba_audio_receiver:handle_info(tick,S),
        ?assertEqual(transport_unavailable,failure(Id,Tried))
    end).

%% The listener's endpoint becomes its `listen:` promise to the publisher;
%% only the publisher's answer to the current attempt reaches the media worker.
listener_promises_its_endpoint_and_takes_only_its_attempts_answer_test() ->
    fixture(fun(S,Id) ->
        R=maps:get(Id,maps:get(subscriptions,S)),Peer=maps:get(device,maps:get(intent,R)),
        Attempt=binary:copy(<<"A">>,32),Inc=binary:copy(<<"E">>,32),Test=self(),
        Media=spawn_link(fun Loop() -> receive {'$gen_cast',M} -> Test ! {media,M},Loop();stop -> ok end end),
        Open=S#{subscriptions := #{Id => R#{state := opening,media := Media,attempt => Attempt,incarnation => Inc,
            source => <<"music">>,descriptor => #{},source_paused => false}}},
        Public=binary:encode_hex(crypto:strong_rand_bytes(32)),
        {noreply,_}=ba_audio_receiver:handle_info({audio_signal,Media,#{<<"kind">> => <<"signal.endpoint">>,
            <<"public">> => Public,<<"ice">> => ?ICE}},Open),
        {Peer,<<"listen:music">>,#{<<"attempt">> := Attempt,<<"incarnation">> := Inc,<<"public">> := Public}}=promised(),
        Answer=ba_stream_format:answer(Attempt,stream_message()),
        {noreply,_}=ba_audio_receiver:handle_info({stream_setup,Peer,{stream,<<"music">>,Answer}},Open),
        receive {media,{signal,#{<<"kind">> := <<"signal.stream">>,<<"ice">> := Sdp}}} ->
            ?assertNotEqual(nomatch,binary:match(Sdp,<<"192.168.1.5 40000 typ host">>))
        after 1000 -> error(no_signal) end,
        Old=ba_stream_format:answer(binary:copy(<<"B">>,32),stream_message()),
        {noreply,Stale}=ba_audio_receiver:handle_info({stream_setup,Peer,{stream,<<"music">>,Old}},Open),
        receive {media,_} -> error(stale_answer_forwarded) after 50 -> ok end,
        ?assertMatch(#{counts := #{stale_media_signal := 1}},ba_diagnostics:view(Stale)),
        unlink(Media),Media ! stop
    end).

%% A publisher refuses an attempt it cannot serve, answering that attempt,
%% and a listener's null stops nothing it does not have.
publisher_refuses_what_it_cannot_serve_test() ->
    fixture(fun(S,_) ->
        Peer=binary:copy(<<"B">>,64),Attempt=binary:copy(<<"A">>,32),
        Listen=ba_stream_format:listen(binary:copy(<<"E">>,32),Attempt,binary:encode_hex(crypto:strong_rand_bytes(32)),?ICE),
        {noreply,_}=ba_audio_receiver:handle_info({stream_setup,Peer,{listen,<<"music">>,Listen}},S),
        ?assertEqual({Peer,<<"stream:music">>,#{<<"attempt">> => Attempt,<<"refused">> => <<"unavailable">>}},promised()),
        {noreply,Same}=ba_audio_receiver:handle_info({stream_setup,Peer,{listen,<<"music">>,null}},S),
        ?assertEqual(maps:get(providers,S),maps:get(providers,Same)),
        ?assertEqual(none,promised())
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
                    {noreply,Next}=ba_audio_receiver:handle_cast(network_changed,Acc),Next
                end,Before,lists:seq(1,3)),
                ?assertEqual(Clock,status()),?assertEqual(undefined,get(test_resync)),
                ?assertEqual(Before,After),
                ?assert(is_process_alive(Media)),?assertEqual(none,promised())
            end,[acquiring,synchronized])
        after
            Media ! stop,erase(test_clock),erase(test_resync)
        end
    end).

stream_message() ->
    #{<<"kind">> => <<"signal.stream">>,<<"public">> => binary:encode_hex(crypto:strong_rand_bytes(32)),
      <<"wrapped">> => binary:encode_hex(crypto:strong_rand_bytes(46)),<<"ssrc">> => 7,<<"rate">> => 48000,
      <<"position">> => 480000,<<"packet_index">> => 65540,<<"ice">> => ?ICE}.
state(Id,S) -> maps:get(state,maps:get(Id,maps:get(subscriptions,S))).
failure(Id,S) -> maps:get(error,maps:get(Id,maps:get(subscriptions,S)),none).
%% What this Device promised through ba_gossip (a stand-in process).
promised() -> receive {promised,Subject,Topic,Value} -> {Subject,Topic,Value} after 50 -> none end.

fixture(Fun) ->
    I = ba_subscription_tests:intent(<<"music">>),Id = maps:get(id,I),Peer = maps:get(device,I),
    Parent = self(),
    Gossip = spawn(fun Loop() -> receive {'$gen_cast',{make,Subject,Topic,Value}} -> Parent ! {promised,Subject,Topic,Value},Loop() end end),
    true = register(ba_gossip,Gossip),
    Session = spawn(fun Loop() -> receive {'$gen_call',From,current} ->
        gen_server:reply(From,{ok,#{policy => #{session => maps:get(session,I),peers => #{Peer => []}}}}),Loop() end end),
    true = register(ba_session,Session),
    Old = application:get_env(ba_core,audio_clock_adapter),application:set_env(ba_core,audio_clock_adapter,?MODULE),
    R = #{intent => I,state => waiting_for_source,media => undefined,retry_at => erlang:monotonic_time(millisecond)-1,packets => 0},
    D = #{sample_rate => 48000,channel_count => 2,clock => <<"test">>},
    %% Any existing file stands in for the engine executable.
    OldPort = os:getenv("BA_AUDIO_ENGINE"),os:putenv("BA_AUDIO_ENGINE",code:which(?MODULE)),
    S = #{subscriptions => #{Id => R},offers => #{{Peer,<<"music">>} => #{incarnation => binary:copy(<<"E">>,32),paused => false,profiles => #{channel => D}}},
        contracts => #{{receive_audio,Peer,<<"music">>} => #{id => binary:copy(<<"C">>,32),revision => 1}},
        suspended => false,resume_after => 100,sources => #{},providers => #{},
        publications => #{},lapsed => [],rejected => 0},
    try Fun(S,Id) after
        [begin exit(P,kill),unregister_if_present(N) end || {N,P} <- [{ba_gossip,Gossip},{ba_session,Session}]],
        case OldPort of false -> os:unsetenv("BA_AUDIO_ENGINE");_ -> os:putenv("BA_AUDIO_ENGINE",OldPort) end,
        case Old of undefined -> application:unset_env(ba_core,audio_clock_adapter);{ok,V} -> application:set_env(ba_core,audio_clock_adapter,V) end
    end.
%% A just-killed owner may drop its name between a check and the unregister.
unregister_if_present(Name) -> try unregister(Name) catch error:badarg -> ok end.
