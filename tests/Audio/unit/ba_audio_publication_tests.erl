-module(ba_audio_publication_tests).
-include_lib("eunit/include/eunit.hrl").

%% A publication is the publisher's promise about one source (gossip topic
%% publication:<source>): an offer while on air, null when off air. The newest
%% revision wins and stays in force until the publisher promises otherwise.

newest_publication_supplies_the_offer_and_off_air_removes_it_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"microphone">>,Wire=wire(Key),
        {noreply,Live}=ba_stream_host:handle_info({publication,Peer,publication(Key,1,Wire)},S),
        ?assertMatch(#{offers := #{{Peer,Key} := #{name := <<"Input">>,profiles := #{channel := _}}}},Live),
        {noreply,Off}=ba_stream_host:handle_info({publication,Peer,publication(Key,2,null)},Live),
        ?assertEqual(#{},maps:get(offers,Off)),
        %% An older on-air promise arriving late does not revive the offer.
        ?assertEqual({noreply,Off},ba_stream_host:handle_info({publication,Peer,publication(Key,1,Wire)},Off))
    end).

%% Audio automation wakes for offer availability, not re-announcements.
offer_availability_notifies_audio_automation_test() ->
    fixture(fun(S,Peer) ->
        listen(),
        try
            Key= <<"microphone">>,Wire=wire(Key),
            {noreply,Live}=ba_stream_host:handle_info({publication,Peer,publication(Key,1,Wire)},S),
            audio_input_changed(),
            {noreply,Again}=ba_stream_host:handle_info({publication,Peer,publication(Key,2,Wire)},Live),
            receive {published_state,_,audio_input_changed,_} -> error(repeated_offer_woke_worker) after 0 -> ok end,
            {noreply,_}=ba_stream_host:handle_info({publication,Peer,publication(Key,3,null)},Again),
            audio_input_changed()
        after unlisten() end
    end).

%% Force the graph write to wait: automation must not be notified while its
%% readable section still contains the previous offer set.
offer_is_published_before_automation_wakes_test() ->
    fixture(fun(S,Peer) ->
        Parent=self(),Key= <<"microphone">>,
        listen(),
        Publisher=spawn(fun() ->
            ok=swarm_published_state:open(ba_stream_host_state),
            Parent ! publisher_ready,
            receive publish ->
                {noreply,_}=ba_stream_host:handle_info(
                    {publication,Peer,publication(Key,1,wire(Key))},S#{publishing => true,rejected => 0}),
                Parent ! publication_done,
                receive stop -> ok end
            end
        end),
        Graph=whereis(swarm_local_graph),
        try
            receive publisher_ready -> ok after 1000 -> error(no_publisher) end,
            ok=sys:suspend(Graph),Publisher ! publish,
            await_graph_write(Graph,100),
            receive {published_state,_,audio_input_changed,_} -> error(notified_before_publication) after 0 -> ok end,
            ok=sys:resume(Graph),audio_input_changed(),
            ?assertMatch(#{offers := [#{device := Peer,source_key := Key}]},ba_stream_host:published_snapshot()),
            receive publication_done -> ok after 1000 -> error(no_publication) end
        after
            _=sys:resume(Graph),Publisher ! stop,
            unlisten()
        end
    end).

await_graph_write(_,0) -> error(no_graph_write);
await_graph_write(Graph,N) ->
    {messages,Messages}=process_info(Graph,messages),
    case [M || {'$gen_call',_,{publish,_,_,_}}=M <- Messages] of
        [_|_] -> ok;
        [] -> receive after 10 -> await_graph_write(Graph,N-1) end
    end.

audio_input_changed() ->
    receive {published_state,_,audio_input_changed,_} -> ok after 1000 -> error(no_audio_input_event) end.

%% A Device on air acquired on_air first (PLAN 4d): listeners do not check.
another_devices_system_audio_is_trusted_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"default-output">>,
        {noreply,Added}=ba_stream_host:handle_info({publication,Peer,publication(Key,1,wire(Key))},S),
        ?assert(maps:is_key({Peer,Key},maps:get(offers,Added)))
    end).

own_source_is_promised_on_start_pause_and_end_test() ->
    fixture(fun(S,_) ->
        Key= <<"default-output">>,Offer=offer(Key),Topic= <<"publication:",Key/binary>>,
        Source=spawn(fun Loop() -> receive {'$gen_call',From,describe} -> gen_server:reply(From,Offer),Loop() end end),
        try
            {reply,ok,Registered}=ba_stream_host:handle_call({register,Source},undefined,S),
            {Topic,#{<<"offer">> := #{<<"source">> := Key,<<"paused">> := false},<<"refresh_levels">> := false}}=promised(),
            {noreply,Paused}=ba_stream_host:handle_info({publication_state,Source,true},Registered),
            {Topic,#{<<"offer">> := #{<<"paused">> := true},<<"refresh_levels">> := false}}=promised(),
            %% No change, no news.
            {noreply,_}=ba_stream_host:handle_info({publication_state,Source,true},Paused),
            nothing_promised(),
            #{monitor := Ref}=maps:get(Key,maps:get(sources,Paused)),
            {noreply,Removed}=ba_stream_host:handle_info({'DOWN',Ref,process,Source,normal},Paused),
            {Topic,#{<<"offer">> := null}}=promised(),
            ?assertEqual(#{},maps:get(sources,Removed))
        after exit(Source,kill) end
    end).

%% A Session's orderly end (Leave, quit): the supervisor stops the sources
%% first, then the receiver. The receiver still promises each source off air.
orderly_end_promises_off_air_test() ->
    fixture(fun(_,_) ->
        Key= <<"default-output">>,Offer=offer(Key),Topic= <<"publication:",Key/binary>>,
        Control=spawn(fun() -> receive stop -> ok end end),true=register(ba_session_control,Control),
        Source=spawn(fun Loop() -> receive {'$gen_call',From,describe} -> gen_server:reply(From,Offer),Loop() end end),
        Trap=process_flag(trap_exit,true),
        try
            {ok,Receiver}=gen_server:start_link(ba_stream_host,[],[]),
            ok=gen_server:call(Receiver,{register,Source}),
            {Topic,#{<<"offer">> := #{<<"source">> := Key}}}=promised(),
            %% Busy (a source that never describes itself holds it ~100 ms), so
            %% the source's 'DOWN' is still queued when the stop arrives.
            Silent=spawn(fun() -> receive never -> ok end end),
            _=gen_server:send_request(Receiver,{register,Silent}),
            Ref=monitor(process,Source),exit(Source,shutdown),
            receive {'DOWN',Ref,process,Source,_} -> ok end,
            exit(Receiver,shutdown),
            receive {'EXIT',Receiver,shutdown} -> ok after 2000 -> error(receiver_did_not_stop) end,
            {Topic,#{<<"offer">> := null}}=promised()
        after
            process_flag(trap_exit,Trap),unregister(ba_session_control),exit(Control,kill),
            receive {'EXIT',_,_} -> ok after 0 -> ok end
        end
    end).

%% A publication whose "not kept" went unanswered (swarm_gossip) has
%% lapsed: no offer until the publisher promises again.
a_lapsed_publication_has_no_offer_until_promised_again_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"microphone">>,Topic= <<"publication:",Key/binary>>,
        Table=ets:new(swarm_gossip,[named_table,public,set]),
        Observer=binary:copy(<<"B">>,64),
        Observe=fun(Rev,Kept,At) ->
            true=ets:insert(Table,{{Observer,Peer,<<"kept:",Topic/binary>>},#{author => Observer,
                subject => Peer,topic => <<"kept:",Topic/binary>>,revision => At,
                value => #{<<"kept">> => Kept,<<"revision">> => Rev}}})
        end,
        try
            {noreply,Live}=ba_stream_host:handle_info({publication,Peer,publication(Key,5,wire(Key))},S),
            ?assertEqual(#{},maps:get(lapses,Live)),
            Now=erlang:system_time(millisecond),
            Observe(5,false,Now-44000),
            {noreply,Pending}=ba_stream_host:handle_info({publication_observed,Peer,Key},Live),
            ?assert(maps:is_key({Peer,Key},maps:get(offers,Pending))),
            {noreply,Armed}=ba_stream_host:handle_info(reconcile,Pending),
            {Ref,Due}=maps:get(timer,Armed),
            ?assert(Due-erlang:monotonic_time(millisecond)=<1000),
            Observe(5,true,Now-43000),
            {noreply,Positive}=ba_stream_host:handle_info({publication_observed,Peer,Key},Armed),
            {noreply,Cancelled}=ba_stream_host:handle_info(reconcile,Positive),
            ?assertEqual(undefined,maps:get(timer,Cancelled)),
            ?assertEqual({noreply,Cancelled},ba_stream_host:handle_info({timeout,Ref,work},Cancelled)),
            Observe(5,false,Now-44000),
            {noreply,Again}=ba_stream_host:handle_info({publication_observed,Peer,Key},Cancelled),
            {noreply,Rearmed}=ba_stream_host:handle_info(reconcile,Again),
            {AgainRef,_}=maps:get(timer,Rearmed),
            Observe(5,false,Now-45000),
            Expiring=Rearmed#{lapses := #{{Peer,Key} => erlang:monotonic_time(millisecond)-1}},
            {noreply,Lapsed}=ba_stream_host:handle_info({timeout,AgainRef,work},Expiring),
            ?assertEqual(#{},maps:get(offers,Lapsed)),
            {noreply,Back}=ba_stream_host:handle_info({publication,Peer,publication(Key,6,wire(Key))},Lapsed),
            ?assert(maps:is_key({Peer,Key},maps:get(offers,Back))),
            ?assertEqual(#{},maps:get(lapses,Back))
        after ets:delete(Table) end
    end).

%% The publisher's answer: still on air, promise again; else off air.
not_kept_is_answered_by_the_source_still_on_air_or_off_air_test() ->
    fixture(fun(S,_) ->
        Parent=self(),
        Gossip=whereis(swarm_gossip),unregister(swarm_gossip),
        Stub=spawn(fun Loop() -> receive {'$gen_cast',M} -> Parent ! {gossip,M},Loop() end end),
        true=register(swarm_gossip,Stub),
        try
            Key= <<"microphone">>,
            {noreply,_}=ba_stream_host:handle_info({not_kept,Key,7},S#{sources := #{Key => #{}}}),
            receive {gossip,{renew,<<"publication:microphone">>,7}} -> ok after 1000 -> error(not_renewed) end,
            {noreply,_}=ba_stream_host:handle_info({not_kept,Key,7},S),
            receive {gossip,{make,self,<<"publication:microphone">>,#{<<"offer">> := null}}} -> ok after 1000 -> error(not_off_air) end,
            %% Its own promise from a run killed on air, replayed: taken back,
            %% unless that source is on air again.
            Self=binary:copy(<<"E">>,64),Mine=S#{self_id => Self},
            Own={publication,Self,publication(Key,7,wire(Key))},
            {noreply,_}=ba_stream_host:handle_info(Own,Mine#{sources := #{Key => #{}}}),
            receive {gossip,_}=M -> error({unexpected,M}) after 50 -> ok end,
            {noreply,After}=ba_stream_host:handle_info(Own,Mine),
            ?assertEqual(#{},maps:get(offers,After)),
            receive {gossip,{make,self,<<"publication:microphone">>,#{<<"offer">> := null}}} -> ok after 1000 -> error(still_on_air) end
        after unregister(swarm_gossip),exit(Stub,kill),register(swarm_gossip,Gossip) end
    end).

%% As swarm_gossip delivers it: the record's value plus its source and revision.
publication(Key,Revision,Wire) ->
    #{<<"source">> => Key,<<"revision">> => Revision,<<"offer">> => Wire,<<"refresh_levels">> => false}.
wire(Key) ->
    Offer=offer(Key),ba_stream_format:offer(Key,maps:get(incarnation,Offer),Offer).
offer(Key) ->
    #{source_key => Key,incarnation => binary:encode_hex(crypto:strong_rand_bytes(16)),
      name => <<"Input">>,paused => false,
      %% Always stereo FLAC at the capture's own rate, on the Session clock.
      profiles => #{channel => #{sample_rate => 48000,channel_count => 2,clock => <<"test">>}}}.
promised() -> receive {promised,Topic,Value} -> {Topic,Value} after 1000 -> error(no_promise) end.
nothing_promised() -> receive {promised,_,_}=M -> error({unexpected_promise,M}) after 50 -> ok end.

%% This Device holds on_air. Gossip is a stand-in that reports this Device's promises.
fixture(F) ->
    {ok,Graph}=swarm_local_graph:start_link(),
    %% The host subscribes to clock_ready at start, as on a Device.
    Pg=case pg:start(swarm_published_state) of {ok,P} -> P;{error,{already_started,_}} -> undefined end,
    Peer=binary:copy(<<"A">>,64),Parent=self(),
    OldSeed=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$E)),
    View=#{local_permissions => [swarm_privileges:wire(on_air)]},
    Membership=spawn(fun Loop() -> receive {'$gen_call',From,current} -> gen_server:reply(From,{ok,View}),Loop() end end),
    Gossip=spawn(fun Loop() -> receive {'$gen_cast',{make,self,Topic,Value}} -> Parent ! {promised,Topic,Value},Loop() end end),
    true=register(swarm_session,Membership),true=register(swarm_gossip,Gossip),
    S=#{sources => #{},offers => #{},subscriptions => #{},providers => #{},publications => #{},lapses => #{},contracts => #{},suspended => false},
    try F(S,Peer) after
        receive reconcile -> ok after 0 -> ok end,
        unregister(swarm_session),unregister(swarm_gossip),gen_server:stop(Graph),
        [gen_server:stop(Pg) || is_pid(Pg)],
        [exit(P,kill) || P <- [Membership,Gossip]],
        case OldSeed of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",OldSeed) end
    end.

%% Stand in for the Device handler: receive the parts' audio_input_changed
%% events (swarm_published_state:notify/1).
%% Stops the pg scope again if it started it, so later tests start their own.
listen() ->
    case pg:start(swarm_published_state) of {ok,Pg} -> put(started_pg,Pg);{error,{already_started,_}} -> ok end,
    ok=pg:join(swarm_published_state,{swarm_session_scope:current(),audio_input_changed},self()).
unlisten() ->
    _=pg:leave(swarm_published_state,{swarm_session_scope:current(),audio_input_changed},self()),
    case erase(started_pg) of undefined -> ok;Pg -> gen_server:stop(Pg) end.
