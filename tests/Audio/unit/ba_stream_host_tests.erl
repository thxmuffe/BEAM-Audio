-module(ba_stream_host_tests).
-include_lib("eunit/include/eunit.hrl").

silence_selects_current_publications_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),
    Peer= <<"peer">>,Mic={Peer,<<"microphone">>},Music={Peer,<<"default-output">>},
    Inc=binary:copy(<<"A">>,32),
    Pub=#{<<"offer">> => #{<<"incarnation">> => Inc}},
    S=#{offers => #{Mic => #{},Music => #{}},publications => #{Mic => Pub,Music => Pub},
        self_id => <<"local">>,sources => #{},subscriptions => #{},providers => #{},queued => true,lapses => #{}},
    Stop=fun(Target) ->
        {noreply,Next}=ba_stream_host:handle_info({published_state,undefined,silence,Target},S),
        Next
    end,
    try
        ?assertEqual([Music],maps:keys(maps:get(offers,Stop(<<"microphones">>)))),
        ?assertEqual([Mic],maps:keys(maps:get(offers,Stop(<<"broadcasts">>)))),
        Off=Stop(<<"all">>),
        ?assertEqual(#{},maps:get(offers,Off)),
        Announce=fun(Id,Revision,Before) ->
            Channel=#{sample_rate => 48000,channel_count => 2,clock => <<"clock">>},
            Wire=ba_stream_format:offer(<<"microphone">>,Id,
                #{name => <<"Mic">>,paused => false,profiles => #{channel => Channel}}),
            Body=#{<<"source">> => <<"microphone">>,<<"offer">> => Wire,<<"revision">> => Revision},
            {noreply,After}=ba_stream_host:handle_info({publication,Peer,Body},Before),After
        end,
        Renewed=Announce(Inc,1,Off),
        ?assertEqual(#{},maps:get(offers,Renewed)),
        Restarted=Announce(binary:copy(<<"B">>,32),2,Renewed),
        ?assertEqual([Mic],maps:keys(maps:get(offers,Restarted)))
    after gen_server:stop(PubSub) end.

published_connections_do_not_wait_for_media_workers_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(ba_stream_host_state),
    _=swarm_link_use:open(),
    Worker=spawn(fun() -> receive stop -> ok end end),
    Sub=#{intent => #{},source => <<"microphone">>,state => active,media => Worker,upstream => <<"source">>},
    S=#{offers => #{},sources => #{},subscriptions => #{sub => Sub},providers => #{},
        publishing => true,suspended => false,rejected => 0},
    Info=#{role => receiver,peer => <<"peer">>,attempt => <<"attempt">>,
        open => true,connected => true,held => false,path => direct},
    try
        _=swarm_published_state:subscribe(ba_media_topology),
        {noreply,S1}=ba_stream_host:handle_info({media_connection,Worker,Info},S),
        receive {published_state,_,ba_media_topology,_} -> ok after 100 -> ?assert(false) end,
        %% Neither this worker nor the owner needs to answer a read request.
        Named=Info#{source_key => <<"microphone">>},
        ?assertEqual([Named],ba_stream_host:published_connections()),
        %% Swarm hears whose links the streams use: a spare and a listener too.
        ?assertEqual([<<"source">>],swarm_link_use:peers()),
        Used=S1#{standbys => #{{sub,<<"spare">>} => #{}},providers => #{{<<"listener">>,<<"wire">>} => #{}}},
        {noreply,_}=ba_stream_host:handle_info({media_connection,Worker,Info#{held := true}},Used),
        ?assertEqual([<<"listener">>,<<"source">>,<<"spare">>],swarm_link_use:peers()),
        Held=Named#{held := true},
        {noreply,S2}=ba_stream_host:handle_info({media_connection,Worker,Held},S1),
        ?assertEqual([Held],ba_stream_host:published_connections()),
        %% A delayed update from an untracked worker cannot add a phantom edge.
        {noreply,S2}=ba_stream_host:handle_info({media_connection,self(),Info},S2),
        ?assertEqual([Held],ba_stream_host:published_connections())
    after
        Worker ! stop,gen_server:stop(Graph),gen_server:stop(PubSub)
    end.

waiting_neighbours_cannot_confirm_without_fresh_audio_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),C=binary:copy(<<"C">>,64),
    Key= <<"music">>,Inc=binary:copy(<<"1">>,32),Search=binary:copy(<<"2">>,32),
    Wire=ba_stream_format:wire(Key,Inc),FeedTopic= <<"feed:",Wire/binary>>,
    Worker=spawn(fun() -> receive stop -> ok end end),
    Intent=#{device => A,source_key => Key,playing => false},
    Sub=#{intent => Intent,upstream => B,incarnation => Inc,descriptor => #{},
          state => active,fresh => false,media => Worker},
    Self=binary:copy(<<"D">>,64),
    S=#{self_id => Self,offers => #{},sources => #{},subscriptions => #{sub => Sub},providers => #{},
        route_inputs => #{Worker => {1,1,{B,Wire,Search},false}},active_inputs => #{1 => 1},
        feeds => #{{stream,1} => ba_stream_route:new(1)},
        peer_paths => #{{A,Key,Inc} => #{B => [A,B]}},
        contracts => #{{publish,C,Key} => #{id => Search,revision => 1}}},
    true=register(swarm_gossip,self()),
    try
        Seek=ba_stream_format:seek(A,Inc,Search,0),
        {noreply,S1}=ba_stream_host:handle_info({stream_setup,C,1,{seek,Wire,Seek}},S),
        receive
            {'$gen_cast',{direct,C,FeedTopic,#{<<"status">> := <<"capacity">>}}} -> ok
        after 200 -> ?assert(false)
        end,
        receive
            {'$gen_cast',{direct,C,FeedTopic,#{<<"status">> := <<"confirmed">>}}} -> ?assert(false)
        after 20 -> ok
        end,
        {noreply,S2}=ba_stream_host:handle_info({media_fresh,Worker,true},S1),
        receive
            {'$gen_cast',{direct,C,FeedTopic,#{<<"status">> := <<"confirmed">>}}} -> ok
        after 200 -> ?assert(false)
        end,
        {noreply,S3}=ba_stream_host:handle_info({media_fresh,Worker,false},S2),
        Search2=binary:copy(<<"3">>,32),
        {noreply,_}=ba_stream_host:handle_info({stream_setup,C,2,{seek,Wire,ba_stream_format:seek(A,Inc,Search2,0)}},S3),
        receive
            {'$gen_cast',{direct,C,FeedTopic,#{<<"status">> := <<"capacity">>}}} -> ok
        after 200 -> ?assert(false)
        end,
        receive
            {'$gen_cast',{direct,C,FeedTopic,#{<<"status">> := <<"confirmed">>}}} -> ?assert(false)
        after 20 -> ok
        end
    after
        unregister(swarm_gossip),Worker ! stop
    end.

search_dedup_and_depth_limit_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    Key= <<"music">>,Inc=binary:copy(<<"1">>,32),
    Search1=binary:copy(<<"4">>,32),Search2=binary:copy(<<"5">>,32),
    S=#{offers => #{},sources => #{},subscriptions => #{},providers => #{},contracts => #{}},
    {noreply,S1}=ba_stream_host:handle_info({stream_setup,B,1,{seek,Key,ba_stream_format:seek(A,Inc,Search1,0)}},S),
    ?assert(maps:is_key(Search1,maps:get(seen,maps:get(discovery,S1)))),
    {noreply,S2}=ba_stream_host:handle_info({stream_setup,B,2,{seek,Key,ba_stream_format:seek(A,Inc,Search2,4)}},S1),
    ?assertEqual(maps:get(discovery,S1),maps:get(discovery,S2)).

confirmed_feed_records_only_confirmed_status_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),C=binary:copy(<<"C">>,64),
    Key= <<"music">>,Inc=binary:copy(<<"1">>,32),Search=binary:copy(<<"6">>,32),
    S=#{offers => #{},sources => #{},subscriptions => #{},providers => #{},contracts => #{}},
    {noreply,S1}=ba_stream_host:handle_info({stream_setup,B,1,{feed,Key,ba_stream_format:feed(A,Inc,Search,capacity)}},S),
    ?assertEqual(#{},maps:get(confirmed_feeds,S1,#{})),
    {noreply,S2}=ba_stream_host:handle_info({stream_setup,B,2,{feed,Key,ba_stream_format:feed(A,Inc,Search,confirmed,[A,B])}},S1),
    {noreply,S3}=ba_stream_host:handle_info({stream_setup,C,1,{feed,Key,ba_stream_format:feed(A,Inc,Search,confirmed,[A,C])}},S2),
    ?assertEqual([B,C],maps:get({A,Key,Inc},maps:get(confirmed_feeds,S3))).

listener_waits_for_a_source_and_can_withdraw_test() ->
    Peer=binary:copy(<<"A">>,64),Key= <<"music">>,Inc=binary:copy(<<"B">>,32),
    Attempt=binary:copy(<<"C">>,32),
    S=#{offers => #{},sources => #{},subscriptions => #{},providers => #{},
        contracts => #{{publish,Peer,Key} => #{id => Attempt,revision => 1}}},
    Request=#{<<"incarnation">> => Inc,<<"attempt">> => Attempt},
    {noreply,S1}=ba_stream_host:handle_info({stream_setup,Peer,1,{listen,Key,Request}},S),
    ?assertEqual(Request,maps:get({Peer,Key},maps:get(pending_listeners,S1))),
    {noreply,S2}=ba_stream_host:handle_info({stream_setup,Peer,2,{listen,Key,null}},S1),
    ?assertEqual(#{},maps:get(pending_listeners,S2)),
    {noreply,S3}=ba_stream_host:handle_info({stream_setup,Peer,3,{listen,Key,Request}},S2),
    {reply,ok,S4}=ba_stream_host:handle_call({clear_contract,publish,Peer,Key},undefined,S3),
    ?assertEqual(#{},maps:get(pending_listeners,S4)).

%% Every Device's system audio shares the source key "default-output": one
%% listener can ask a relay for two such publications, told apart by incarnation.
listener_can_ask_one_peer_for_two_publications_with_the_same_source_key_test() ->
    Peer=binary:copy(<<"A">>,64),Key= <<"default-output">>,
    Inc1=binary:copy(<<"1">>,32),Inc2=binary:copy(<<"2">>,32),
    W1=ba_stream_format:wire(Key,Inc1),W2=ba_stream_format:wire(Key,Inc2),
    ?assertEqual({Key,Inc1},ba_stream_format:unwire(W1)),
    S=#{offers => #{},sources => #{},subscriptions => #{},providers => #{},
        contracts => #{{publish,Peer,Key} => #{id => Inc1,revision => 1}}},
    Ask=fun(Inc,Attempt) -> #{<<"incarnation">> => Inc,<<"attempt">> => binary:copy(Attempt,32)} end,
    {noreply,S1}=ba_stream_host:handle_info({stream_setup,Peer,1,{listen,W1,Ask(Inc1,<<"C">>)}},S),
    {noreply,S2}=ba_stream_host:handle_info({stream_setup,Peer,1,{listen,W2,Ask(Inc2,<<"D">>)}},S1),
    ?assertEqual(2,map_size(maps:get(pending_listeners,S2))),
    {noreply,S3}=ba_stream_host:handle_info({stream_setup,Peer,2,{listen,W1,null}},S2),
    ?assertEqual([{Peer,W2}],maps:keys(maps:get(pending_listeners,S3))),
    {reply,ok,S4}=ba_stream_host:handle_call({clear_contract,publish,Peer,Key},undefined,S3),
    ?assertEqual(#{},maps:get(pending_listeners,S4)).

%% A relay at capacity refuses; the listener asks another confirmed neighbour next
%% instead of the same one every second.
capacity_refusal_sends_the_listener_to_another_neighbour_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    Key= <<"music">>,Inc=binary:copy(<<"1">>,32),Attempt=binary:copy(<<"2">>,32),
    Worker=spawn(fun() -> receive stop -> ok end end),
    Sub=#{intent => #{device => A,source_key => Key,playing => false},upstream => B,incarnation => Inc,
          attempt => Attempt,descriptor => #{},state => opening,media => Worker,retry_at => 0},
    S=#{offers => #{},sources => #{},subscriptions => #{sub => Sub},providers => #{},self_id => binary:copy(<<"D">>,64)},
    true=register(swarm_gossip,self()),
    try
        Refusal=ba_stream_format:refused(Attempt,capacity),
        {noreply,S1}=ba_stream_host:handle_info({stream_setup,B,1,{stream,ba_stream_format:wire(Key,Inc),Refusal}},S),
        ?assertMatch(#{refused := #{{sub,B} := _}},S1),
        Until=maps:get({sub,B},maps:get(refused,S1)),
        ?assert(Until>erlang:monotonic_time(millisecond))
    after
        unregister(swarm_gossip),Worker ! stop
    end.

first_connected_neighbour_becomes_the_subscription_and_survives_failure_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),C=binary:copy(<<"C">>,64),Key= <<"music">>,
    Worker1=spawn(fun() -> receive stop -> ok end end),Worker2=spawn(fun() -> receive stop -> ok end end),
    M1=monitor(process,Worker1),M2=monitor(process,Worker2),
    Intent=#{device => A,source_key => Key,playing => false},
    First=#{intent => Intent,upstream => B,attempt => binary:copy(<<"1">>,32),state => opening,
        media => Worker1,monitor => M1,source_paused => false,retry_at => 0},
    Other=First#{upstream := C,attempt := binary:copy(<<"2">>,32),media := Worker2,monitor := M2},
    S=#{offers => #{},sources => #{},subscriptions => #{sub => First},providers => #{},
        standbys => #{{sub,C} => Other}},
    true=register(swarm_gossip,self()),
    try
        {noreply,S1}=ba_stream_host:handle_info({media_transport,Worker2,open},S),
        ?assertMatch(#{subscriptions := #{sub := #{media := Worker2,state := active}},
                       standbys := #{{sub,B} := #{media := Worker1}}},S1),
        {noreply,S2}=ba_stream_host:handle_info({'DOWN',M2,process,Worker2,normal},S1),
        ?assertMatch(#{subscriptions := #{sub := #{media := Worker1,state := opening}}},S2)
    after
        unregister(swarm_gossip),demonitor(M1,[flush]),demonitor(M2,[flush]),
        Worker1 ! stop,Worker2 ! stop
    end.

%% A dead provider must release its attempt instead of rejecting every fresh
%% receiver subscription after a lost close/endpoint during a network change.
%% Late failure events from an older ICE connection must leave its replacement.
failed_ice_ends_only_the_current_attempt_test() ->
    S=#{conn => 42,role => provider,open => true,path => direct},
    Event=fun(C) -> {ba_audio_engine,self(),#{event => <<"ice_state">>,conn => C,state => <<"failed">>}} end,
    ?assertEqual({noreply,S},ba_media_session:handle_info(Event(41),S)),
    {stop,Reason,Closed}=ba_media_session:handle_info(Event(42),S),
    ?assertEqual({shutdown,ice_failed},Reason),
    ?assertEqual(ice_failed,swarm_diagnostics:reason(Reason)),
    ?assertEqual(failed,maps:get(path,Closed)),
    ?assertEqual(1,maps:get(ice_failures,Closed)).

same_contract_is_a_noop_and_stale_revision_is_rejected_test() ->
    Peer = binary:copy(<<"A">>,64),Id = binary:copy(<<"B">>,32),Key = {subscribe,Peer,<<"music">>},
    S = #{contracts => #{Key => #{id => Id,revision => 2}},subscriptions => retained_media_and_buffers},
    ?assertEqual({reply,ok,S},ba_stream_host:handle_call({contract,subscribe,Peer,<<"music">>,Id,2},undefined,S)),
    ?assertEqual({reply,{error,stale_contract},S},ba_stream_host:handle_call({contract,subscribe,Peer,<<"music">>,Id,1},undefined,S)).

%% The native engine is the only transport: catalogue offers must name it.
only_engine_offers_are_accepted_test() ->
    Base = #{<<"kind">> => <<"catalog.offer">>,<<"source">> => <<"music">>,<<"incarnation">> => binary:copy(<<"A">>,32),
        <<"name">> => <<"Music">>,<<"paused">> => false,<<"rate">> => 48000,<<"channels">> => 2,
        <<"clock">> => <<"clock">>},
    Profile = ba_stream_format:wire_profile(),
    ?assertEqual(ok,ba_stream_format:validate(Base#{<<"transport">> => Profile})),
    Descriptor=#{sample_rate => 48000,channel_count => 2,clock => <<"clock">>},
    ?assertEqual(Base#{<<"transport">> => Profile},
        ba_stream_format:offer(<<"music">>,binary:copy(<<"A">>,32),
            #{name => <<"Music">>,paused => false,profiles => #{channel => Descriptor}})),
    ?assertError(unsupported_transport,ba_stream_format:validate(Base#{<<"transport">> => <<"engine_flac_srtp_v2">>})),
    ?assertError(_,ba_stream_format:validate(Base#{<<"transport">> => <<"gst_aac_rtp_v2">>})),
    ?assertError(_,ba_stream_format:validate(Base)),
    ?assertError(_,ba_stream_format:validate(Base#{<<"transport">> => Profile,<<"format">> => <<"float32_le">>})).

%% The stream key reaches only the receiver holding the matching X25519 key,
%% for this attempt only.
stream_key_wraps_for_one_receiver_and_attempt_test() ->
    {ProviderPublic,ProviderPrivate}=crypto:generate_key(ecdh,x25519),
    {ReceiverPublic,ReceiverPrivate}=crypto:generate_key(ecdh,x25519),
    {_,OtherPrivate}=crypto:generate_key(ecdh,x25519),
    Key=crypto:strong_rand_bytes(30),Attempt=binary:copy(<<"A">>,32),
    Wrapped=ba_media_session:wrap(Key,crypto:compute_key(ecdh,ReceiverPublic,ProviderPrivate,x25519),Attempt),
    ?assertEqual(46,byte_size(Wrapped)),
    ?assertEqual(Key,ba_media_session:unwrap(Wrapped,crypto:compute_key(ecdh,ProviderPublic,ReceiverPrivate,x25519),Attempt)),
    ?assertError(stream_key_unwrap_failed,
        ba_media_session:unwrap(Wrapped,crypto:compute_key(ecdh,ProviderPublic,OtherPrivate,x25519),Attempt)),
    ?assertError(stream_key_unwrap_failed,
        ba_media_session:unwrap(Wrapped,crypto:compute_key(ecdh,ProviderPublic,ReceiverPrivate,x25519),binary:copy(<<"B">>,32))).

%% Stream setup records (ONE_MESSAGING_PATH 2): exact fields, keys never in
%% the clear, and the ICE description as compact candidates.
stream_setup_records_are_validated_test() ->
    Attempt=binary:copy(<<"B">>,32),Public=binary:encode_hex(crypto:strong_rand_bytes(32)),
    Ice = <<"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\na=candidate:1 1 UDP 2122317823 192.168.1.5 40000 typ host\r\n">>,
    Listen=ba_stream_format:listen(binary:copy(<<"A">>,32),Attempt,Public,Ice),
    ?assertEqual(ok,ba_stream_format:check_listen(Listen)),
    ?assertEqual(ok,ba_stream_format:check_listen(null)),
    ?assertError(_,ba_stream_format:listen(binary:copy(<<"A">>,32),Attempt,Public,<<"no credentials">>)),
    ?assertError(_,ba_stream_format:check_listen(Listen#{<<"key">> => <<"plain">>})),
    Stream=#{<<"kind">> => <<"signal.stream">>,<<"public">> => Public,<<"wrapped">> => binary:encode_hex(crypto:strong_rand_bytes(46)),
        <<"ssrc">> => 1234,<<"rate">> => 96000,<<"position">> => 480000,<<"ice">> => Ice,<<"packet_index">> => 65540},
    Answer=ba_stream_format:answer(Attempt,Stream),
    ?assertEqual(ok,ba_stream_format:check_stream(Answer)),
    ?assertEqual(maps:remove(<<"ice">>,Stream),maps:remove(<<"ice">>,ba_stream_format:stream(Answer))),
    ?assertError(_,ba_stream_format:check_stream(Answer#{<<"key">> => <<"plain">>})),
    %% The device's own rate, never converted, but only standard rates.
    ?assertError(_,ba_stream_format:check_stream(Answer#{<<"rate">> := 50000})),
    [?assertError(_,ba_stream_format:check_stream(Answer#{<<"position">> := Bad})) || Bad <- [-1,<<"soon">>]],
    ?assertError(_,ba_stream_format:check_stream(maps:remove(<<"packet_index">>,Answer))),
    [?assertError(_,ba_stream_format:check_stream(Answer#{<<"packet_index">> := Bad})) || Bad <- [-1,16#1000000000000]],
    ?assertMatch(#{<<"refused">> := <<"closed">>},ba_stream_format:refused(Attempt,closed)),
    ?assertError(_,ba_stream_format:check_stream(#{<<"attempt">> => Attempt,<<"refused">> => <<"bored">>})),
    ?assertError(_,ba_stream_format:refused(Attempt,bored)).

%% A Mac's description (2026-11-29): credentials and candidates survive the
%% compact form; the best eight are kept; unusable lines are dropped.
compact_ice_keeps_candidates_test() ->
    Sdp = <<"a=ice-ufrag:1RY+\r\na=ice-pwd:I7Jmq/MpLHr7W1RkNIfo0j\r\n"
            "a=candidate:1 1 UDP 2116026367 fda4:933f:d7ff:a000:44d:84fe:fa20:a93e 62156 typ host\r\n"
            "a=candidate:2 1 UDP 2114977535 192.168.1.132 62156 typ host\r\n"
            "a=candidate:3 1 UDP 1678769407 91.145.90.96 62156 typ srflx raddr 0.0.0.0 rport 0\r\n"
            "a=candidate:4 1 TCP 1 192.168.1.132 9 typ host\r\n"
            "a=candidate:5 1 UDP 7 printer.local 62156 typ host\r\n"
            "a=end-of-candidates\r\na=ice-options:ice2\r\n">>,
    Compact=ba_stream_format:compact_ice(Sdp),
    ?assertMatch(#{<<"u">> := <<"1RY+">>,<<"p">> := <<"I7Jmq/MpLHr7W1RkNIfo0j">>,<<"c">> := [_,_,_]},Compact),
    Back=ba_stream_format:expand_ice(Compact),
    [?assertNotEqual(nomatch,binary:match(Back,Part)) || Part <- [<<"a=ice-ufrag:1RY+\r\n">>,<<"a=ice-pwd:I7Jmq/MpLHr7W1RkNIfo0j\r\n">>,
        <<"2116026367 fda4:933f:d7ff:a000:44d:84fe:fa20:a93e 62156 typ host">>,<<"2114977535 192.168.1.132 62156 typ host">>,
        <<"1678769407 91.145.90.96 62156 typ srflx">>,<<"a=end-of-candidates">>]],
    Many=iolist_to_binary([<<"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\n">>|
        [[<<"a=candidate:">>,integer_to_binary(N),<<" 1 UDP ">>,integer_to_binary(N),<<" 10.0.0.">>,integer_to_binary(N),<<" 5000 typ host\r\n">>]
            || N <- lists:seq(1,12)]]),
    #{<<"c">> := Kept}=ba_stream_format:compact_ice(Many),
    ?assertEqual(lists:seq(12,5,-1),[P || [P,_,_,_] <- Kept]).

partial_ice_stays_partial_when_signalled_test() ->
    Sdp = <<"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\n"
            "a=candidate:1 1 UDP 42 127.0.0.1 5000 typ host\r\n">>,
    Partial=ba_stream_format:compact_ice(Sdp),
    ?assertMatch(#{<<"done">> := false},Partial),
    ?assertEqual(nomatch,binary:match(ba_stream_format:expand_ice(Partial),<<"a=end-of-candidates">>)),
    Complete=ba_stream_format:compact_ice(<<Sdp/binary,"a=end-of-candidates\r\n">>),
    ?assertNot(maps:is_key(<<"done">>,Complete)),
    ?assertNotEqual(nomatch,binary:match(ba_stream_format:expand_ice(Complete),<<"a=end-of-candidates">>)).

backup_path_must_not_depend_on_receiver_test() ->
    Origin=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Self=binary:copy(<<"C">>,64),
    Key= <<"music">>,Inc=binary:copy(<<"1">>,32),Search=binary:copy(<<"2">>,32),
    S=#{self_id => Self,offers => #{},sources => #{},subscriptions => #{},providers => #{},contracts => #{}},
    Feed=fun(Path) -> ba_stream_format:feed(Origin,Inc,Search,confirmed,Path) end,
    {noreply,Dependent}=ba_stream_host:handle_info({stream_setup,Peer,1,{feed,Key,Feed([Origin,Self,Peer])}},S),
    ?assertEqual(#{},maps:get(confirmed_feeds,Dependent)),
    {noreply,Independent}=ba_stream_host:handle_info({stream_setup,Peer,2,{feed,Key,Feed([Origin,Peer])}},Dependent),
    ?assertEqual([Peer],maps:get({Origin,Key,Inc},maps:get(confirmed_feeds,Independent))),
    {noreply,Withdrawn}=ba_stream_host:handle_info({stream_setup,Peer,3,{feed,Key,Feed([Origin,Self,Peer])}},Independent),
    ?assertEqual(#{},maps:get(confirmed_feeds,Withdrawn)),
    ?assertError({badmatch,false},Feed([Origin,Peer,Peer])),
    ?assertError({badmatch,false},Feed([Peer,Origin])).

promotion_replaces_stale_source_and_prunes_circular_input_test() ->
    [Origin,B,C,Self]=[binary:copy(<<X>>,64) || X <- "ABCD"],
    Inc=binary:copy(<<"1">>,32),Key= <<"music">>,Pub={Origin,Key,Inc},
    Wire=ba_stream_format:wire(Key,Inc),
    Worker=spawn(fun() -> receive stop -> ok end end),
    Intent=#{device => Origin,source_key => Key,playing => false},
    First=#{intent => Intent,incarnation => Inc,upstream => B,state => active,
            media => self(),fresh => true,attempt => Inc,retry_at => 0},
    Other=First#{upstream := C,media := Worker},
    S=#{self_id => Self,sources => #{},subscriptions => #{sub => First},
        standbys => #{{sub,C} => Other},active_inputs => #{1 => 1},
        feeds => #{{stream,1} => #{mode => standby,primary => 2}},
        route_inputs => #{self() => {1,1,{B,Wire,Inc},false},Worker => {1,2,{C,Wire,Inc},true}},
        peer_paths => #{Pub => #{B => [Origin,B],C => [Origin,C]}}},
    true=register(swarm_gossip,self()),
    try
        ?assertEqual([Origin,C,Self],ba_stream_routing:source_path(Pub,S)),
        Loop=S#{peer_paths := #{Pub => #{B => [Origin,Self,B],C => [Origin,C]}}},
        Next=ba_stream_routing:prune_inputs(sub,First,Pub,[B,C],Loop),
        ?assertMatch(#{subscriptions := #{sub := #{media := Worker,upstream := C}}},Next),
        ?assertEqual(#{},maps:get(standbys,Next)),
        ?assertEqual([Origin,C,Self],ba_stream_routing:source_path(Pub,Next)),
        receive {'$gen_cast',{direct,B,_,null}} -> ok after 100 -> error(loop_not_withdrawn) end,
        receive {'$gen_cast',close} -> ok after 100 -> error(loop_not_closed) end
    after unregister(swarm_gossip),Worker ! stop end.

prefer_another_provider_after_setup_timeout_test() ->
    S=ba_stream_routing:after_exit(sub,b,engine_setup_timeout,#{}),
    ?assertEqual([c,d,b],ba_stream_routing:prioritize(sub,[b,c,d],S)),
    ?assertEqual([b],ba_stream_routing:prioritize(sub,[b],S)),
    ?assertEqual([b,c],ba_stream_routing:prioritize(other,[b,c],S)).

off_air_drops_only_that_publishers_listening_test() ->
    Sub=fun(Peer) -> #{intent => #{device => Peer,source_key => <<"mic">>},media => self()} end,
    S=#{subscriptions => #{a => Sub(<<"A">>)},standbys => #{},tails => #{{7,<<"x">>} => []}},
    ?assertEqual(S,ba_stream_builder:silence(<<"B">>,<<"mic">>,S)),
    ?assertEqual(#{},maps:get(tails,ba_stream_builder:silence(<<"A">>,<<"mic">>,S))),
    ?assert(receive {'$gen_cast',drop} -> true after 0 -> false end).
