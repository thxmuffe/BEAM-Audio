-module(ba_audio_publication_tests).
-include_lib("eunit/include/eunit.hrl").

%% A publication is the publisher's promise about one source (gossip topic
%% publication:<source>): an offer while on air, null when off air. The newest
%% revision wins and stays in force until the publisher promises otherwise.

newest_publication_supplies_the_offer_and_off_air_removes_it_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"microphone">>,Wire=wire(Key),
        {noreply,Live}=ba_audio_receiver:handle_info({publication,Peer,publication(Key,1,Wire)},S),
        ?assertMatch(#{offers := #{{Peer,Key} := #{name := <<"Input">>,profiles := #{channel := _}}}},Live),
        {noreply,Off}=ba_audio_receiver:handle_info({publication,Peer,publication(Key,2,null)},Live),
        ?assertEqual(#{},maps:get(offers,Off)),
        %% An older on-air promise arriving late does not revive the offer.
        ?assertEqual({noreply,Off},ba_audio_receiver:handle_info({publication,Peer,publication(Key,1,Wire)},Off))
    end).

system_audio_needs_on_air_but_a_microphone_does_not_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"default-output">>,
        {noreply,Rejected}=ba_audio_receiver:handle_info({publication,Peer,publication(Key,1,wire(Key))},S),
        ?assertEqual(#{},maps:get(offers,Rejected)),
        Mic= <<"microphone">>,
        {noreply,Added}=ba_audio_receiver:handle_info({publication,Peer,publication(Mic,2,wire(Mic))},Rejected),
        ?assert(maps:is_key({Peer,Mic},maps:get(offers,Added)))
    end).

own_source_is_promised_on_start_pause_and_end_test() ->
    fixture(fun(S,_) ->
        Key= <<"default-output">>,Offer=offer(Key),Topic= <<"publication:",Key/binary>>,
        Source=spawn(fun Loop() -> receive {'$gen_call',From,describe} -> gen_server:reply(From,Offer),Loop() end end),
        try
            {reply,ok,Registered}=ba_audio_receiver:handle_call({register,Source},undefined,S),
            {Topic,#{<<"offer">> := #{<<"source">> := Key,<<"paused">> := false},<<"refresh_levels">> := true}}=promised(),
            {noreply,Paused}=ba_audio_receiver:handle_info({publication_state,Source,true},Registered),
            {Topic,#{<<"offer">> := #{<<"paused">> := true},<<"refresh_levels">> := false}}=promised(),
            %% No change, no news.
            {noreply,_}=ba_audio_receiver:handle_info({publication_state,Source,true},Paused),
            nothing_promised(),
            #{monitor := Ref}=maps:get(Key,maps:get(sources,Paused)),
            {noreply,Removed}=ba_audio_receiver:handle_info({'DOWN',Ref,process,Source,normal},Paused),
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
            {ok,Receiver}=gen_server:start_link(ba_audio_receiver,[],[]),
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

%% A publication whose "not kept" went unanswered (ba_session_gossip) has
%% lapsed: no offer until the publisher promises again.
a_lapsed_publication_has_no_offer_until_promised_again_test() ->
    fixture(fun(S,Peer) ->
        Key= <<"microphone">>,Topic= <<"publication:",Key/binary>>,
        Table=ets:new(ba_session_gossip,[named_table,public,set]),
        Promised=fun(Rev) -> true=ets:insert(Table,{{Peer,Peer,Topic},#{author => Peer,subject => Peer,topic => Topic,revision => Rev,value => #{}}}) end,
        try
            Promised(5),
            {noreply,Live}=ba_audio_receiver:handle_info({publication,Peer,publication(Key,5,wire(Key))},S),
            ?assertEqual(Live,ba_audio_receiver:lapses(Live)),
            Observer=binary:copy(<<"B">>,64),
            true=ets:insert(Table,{{Observer,Peer,<<"kept:",Topic/binary>>},#{author => Observer,subject => Peer,topic => <<"kept:",Topic/binary>>,
                revision => erlang:system_time(millisecond)-45000,value => #{<<"kept">> => false,<<"revision">> => 5}}}),
            Lapsed=ba_audio_receiver:lapses(Live),
            ?assertEqual(#{},maps:get(offers,Lapsed)),
            Promised(6),
            {noreply,Back}=ba_audio_receiver:handle_info({publication,Peer,publication(Key,6,wire(Key))},Lapsed),
            ?assert(maps:is_key({Peer,Key},maps:get(offers,ba_audio_receiver:lapses(Back))))
        after ets:delete(Table) end
    end).

%% The publisher's answer: still on air, promise again; else off air.
not_kept_is_answered_by_the_source_still_on_air_or_off_air_test() ->
    fixture(fun(S,_) ->
        Parent=self(),
        Gossip=whereis(ba_session_gossip),unregister(ba_session_gossip),
        Stub=spawn(fun Loop() -> receive {'$gen_cast',M} -> Parent ! {gossip,M},Loop() end end),
        true=register(ba_session_gossip,Stub),
        try
            Key= <<"microphone">>,
            {noreply,_}=ba_audio_receiver:handle_info({not_kept,Key,7},S#{sources := #{Key => #{}}}),
            receive {gossip,{renew,<<"publication:microphone">>,7}} -> ok after 1000 -> error(not_renewed) end,
            {noreply,_}=ba_audio_receiver:handle_info({not_kept,Key,7},S),
            receive {gossip,{make,self,<<"publication:microphone">>,#{<<"offer">> := null}}} -> ok after 1000 -> error(not_off_air) end
        after unregister(ba_session_gossip),exit(Stub,kill),register(ba_session_gossip,Gossip) end
    end).

%% As ba_session_gossip delivers it: the record's value plus its source and revision.
publication(Key,Revision,Wire) ->
    #{<<"source">> => Key,<<"revision">> => Revision,<<"offer">> => Wire,<<"refresh_levels">> => false}.
wire(Key) ->
    Offer=offer(Key),ba_audio_stream_protocol:offer(Key,maps:get(incarnation,Offer),Offer).
offer(Key) ->
    #{source_key => Key,incarnation => binary:encode_hex(crypto:strong_rand_bytes(16)),
      name => <<"Input">>,paused => false,
      %% Always stereo FLAC at the capture's own rate, on the Session clock.
      profiles => #{channel => #{sample_rate => 48000,channel_count => 2,clock => <<"test">>}}}.
promised() -> receive {promised,Topic,Value} -> {Topic,Value} after 1000 -> error(no_promise) end.
nothing_promised() -> receive {promised,_,_}=M -> error({unexpected_promise,M}) after 50 -> ok end.

%% This Device holds on_air; the peer holds nothing. Gossip is a stand-in
%% that reports this Device's promises.
fixture(F) ->
    Peer=binary:copy(<<"A">>,64),Parent=self(),
    OldSeed=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$E)),
    {Pub,_}=ba_device_store:identity(),
    View=#{device_privileges => #{binary:encode_hex(Pub) => [ba_session_privileges:wire(on_air)]}},
    Membership=spawn(fun Loop() -> receive {'$gen_call',From,current} -> gen_server:reply(From,{ok,View}),Loop() end end),
    Gossip=spawn(fun Loop() -> receive {'$gen_cast',{make,self,Topic,Value}} -> Parent ! {promised,Topic,Value},Loop() end end),
    true=register(ba_session_membership,Membership),true=register(ba_session_gossip,Gossip),
    S=#{sources => #{},offers => #{},subscriptions => #{},providers => #{},publications => #{},lapsed => [],contracts => #{}},
    try F(S,Peer) after
        unregister(ba_session_membership),unregister(ba_session_gossip),
        [exit(P,kill) || P <- [Membership,Gossip]],
        case OldSeed of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",OldSeed) end
    end.
