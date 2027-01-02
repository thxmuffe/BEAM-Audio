-module(swarm_gossip_server_tests).
-export([gossip_topic/1,gossip_event/1]).
-export([protocols/0,valid_read/1,read_lane/1,handle_read/3,check_reply/2]).
-include_lib("eunit/include/eunit.hrl").

topic_policy_test() ->
    Id=binary:copy(<<"A">>,32),
    Chat=swarm_gossip_record:topic(<<"chat:",Id/binary>>),
    ?assertMatch(#{kind := chat,subject := session},Chat),
    ?assertEqual(river,swarm_gossip_record:delivery(Chat)),
    ?assertEqual(always,swarm_gossip_record:forwarding(Chat)),
    ?assertEqual(staggered,swarm_gossip_record:priority(Chat)),
    ?assert(swarm_gossip_record:retained(Chat)),
    Here=swarm_gossip_record:topic(<<"here">>),
    ?assertEqual(neighbours,swarm_gossip_record:delivery(Here)),
    ?assertNot(swarm_gossip_record:retained(Here)),
    ?assertMatch(#{kind := collect_answer},swarm_gossip_record:topic(<<"collect_answer:",Id/binary,":0">>)),
    ?assertError({unknown_topic,_},swarm_gossip_record:topic(<<"unknown:",Id/binary>>)).

device() -> {P,K}=crypto:generate_key(eddsa,ed25519),{binary:encode_hex(P),K}.
context() ->
    Session=binary:copy(<<"A">>,32),{Inv,InvKey}=swarm_authentication:invitation_key(binary:copy(<<"5">>,32)),
    {Session,InvKey,#{session => Session,invitation => Inv}}.
signer(Session,InvKey,Ctx) ->
    {Id,Key}=device(),{Id,Key,Ctx#{join => swarm_authentication:join(Session,Id,InvKey)}}.
now_ms() -> erlang:system_time(millisecond).
%% A value for a neighbours-only topic: playback state. "Studio" differs from the others.
facts(<<"Studio">>) -> #{<<"playing">> => false,<<"failed">> => true,<<"started">> => false};
facts(_) -> #{<<"playing">> => false,<<"failed">> => false,<<"started">> => false}.

%% A process state as init/1 and view/1 leave it, for driving the callbacks.
with_state(F) -> with_state([<<"B">>,<<"C">>],F).
with_state(Peers,F) ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Table=ets:new(swarm_gossip,[named_table,public,set]),
    %% Fake transport endpoints only. Tests exercise production wire encoding,
    %% callbacks and forwarding, with UDP and Reception recorded separately.
    Test=self(),
    URL= <<"ws://127.0.0.1:7777/reception">>,
    Receptions=spawn_link(fun Loop() -> receive {'$gen_cast',{send,To,_,#{<<"packet">> := Packet}}} ->
        Test ! {reception,To,base64:decode(Packet)},Loop() end end),
    {ok,Graph}=swarm_local_graph:start_link(),
    %% Device-list replies use a scoped label without a launcher identity.
    ok=swarm_published_state:open(swarm_label_instance),
    ok=swarm_published_state:publish(swarm_label_instance,swarm_hex:random(16)),
    _=swarm_published_state:open(swarm_reception_state),
    ok=swarm_published_state:publish(swarm_reception_state,#{send => #{
        session => Session,routes => #{},aliases => [Session],primary => URL,urls => [URL],
        bound => #{URL => Receptions},views => #{URL => #{connected => true}}}}),
    Paths=ets:new(swarm_direct_path,[named_table,public,set]),
    Agents=[spawn_link(fun Loop() -> receive {'$gen_cast',{send_data,Packet}} ->
        Test ! {udp,Peer,Packet},Loop() end end) || Peer <- Peers],
    true=ets:insert(Paths,lists:zip(Peers,Agents)++[{{neighbour,Peer},true} || Peer <- Peers]),
    %% The lanes, handing over without waiting for a worker.
    Lanes=[element(2,{ok,_}=swarm_gossip_lane:start_link(Lane,none)) || {Lane,_,_} <- swarm_gossip_owners:lanes()],
    flush(),
    put(envelope,crypto:strong_rand_bytes(32)),put(session,Session),
    try F(#{id => Id,private => Key,context => C,peers => Peers,records => #{},read_routes => undefined,
            pending => #{},heard => #{},introductions => #{},neighbour_records => #{},banned => #{},river_packets => #{},river_fp => #{},greeting => #{},tree => swarm_gossip_tree:new(),outbox => #{},waiting => #{},
            envelope => get(envelope),rejected => 0},
          {Session,InvKey,Ctx})
    after
        [begin unlink(P),exit(P,kill) end || P <- [Receptions|Agents++Lanes]],
        ets:delete(Paths),ets:delete(Table),gen_server:stop(Graph)
    end.
%% with_state, with a stand-in Session process that collects what gossip
%% hands it (session_event/0).
with_session(F) ->
    with_state(fun(S,Ctx) ->
        Test=self(),
        Session=spawn(fun Loop() -> receive {'$gen_cast',Event} -> Test ! {session,Event},Loop() end end),
        true=register(swarm_membership,Session),
        try F(S,Ctx) after unregister(swarm_membership),exit(Session,kill) end
    end).
%% Meeting a neighbour (encountered) is not an event under test.
session_event() ->
    receive {session,{encountered,_,_}} -> session_event();{session,wishes_changed} -> session_event();{session,E} -> E after 200 -> none end.
sent() -> receive {reception,To,Packet} -> {To,open(Packet)} after 75 -> none end.
udp() -> receive {udp,To,Packet} -> {To,open(Packet)} after 75 -> none end.
seal(Payload) -> swarm_gossip_seal:seal(get(envelope),get(session),Payload).
open(Sealed) -> swarm_gossip_seal:open(get(envelope),get(session),Sealed).
pushed() -> case udp() of {To,M} -> [{[To],M}|pushed()];none -> [] end.
flush() -> receive _ -> flush() after 0 -> ok end.
input(Via,Peer,Kind,Packet,S) ->
    Message=case Packet of #{} -> Packet;_ -> #{<<"kind">> => Kind,<<"record">> => {bytes,Packet}} end,
    Wire=seal(Message),
    Event=case Via of udp -> {datagram,Peer,Wire};reception -> {reception_delivery,test,Peer,base64:encode(Wire)} end,
    {noreply,Next}=info(Event,S),Next.
river(Peer,Packet,S) -> input(udp,Peer,<<"river">>,Packet,S).
target(Peer,Packet,S) -> input(reception,Peer,<<"control">>,Packet,S).
cast(M,S) -> {noreply,Next}=swarm_gossip_server:handle_cast(M,S),drain(Next).

%% Wire-behaviour assertions run after admitted background work. Scheduling
%% itself is checked separately in swarm_gossip_work_tests.
info(M,S) ->
    {noreply,Next}=swarm_gossip_server:handle_info(M,S),
    Ready=drain(Next),
    case M=:=flush_outbox andalso map_size(maps:get(outbox,Ready,#{}))>0 of
        true -> info(flush_outbox,Ready);
        false -> {noreply,Ready}
    end.
drain(#{bulk := #{timer := Ref}}=S) when is_reference(Ref) ->
    erlang:cancel_timer(Ref),
    {noreply,Next}=swarm_gossip_server:handle_info({timeout,Ref,gossip_bulk},S),drain(Next);
drain(S) -> S.

%% ---- Records ----------------------------------------------------------------------
%% A long Chat line goes as chat:<id>:<n> parts, each saying how many; a full
%% part, a debug one, still fits one record.
chat_parts_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),Line=binary:copy(<<"9">>,32),
    {Max,Parts}={800,16},
    Full=binary:copy(<<"x">>,Max),
    Part=swarm_gossip_record:sign(C,Id,Key,{Session,<<"chat:",Line/binary,":",(integer_to_binary(Parts))/binary>>,
        #{<<"text">> => Full,<<"of">> => Parts,<<"level">> => <<"debug">>}},Now),
    ?assertMatch({ok,#{topic := <<"chat:",_:32/binary,":16">>}},swarm_gossip_record:check(Part,Ctx,Now)),
    Debug=swarm_gossip_record:sign(C,Id,Key,{Session,<<"chat:",Line/binary>>,#{<<"text">> => Full,<<"level">> => <<"debug">>}},Now),
    ?assertMatch({ok,_},swarm_gossip_record:check(Debug,Ctx,Now)),
    [?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Session,Topic,Value},Now)) || {Topic,Value} <- [
        {<<"chat:",Line/binary,":0">>,#{<<"text">> => <<"a">>,<<"of">> => 2}},
        {<<"chat:",Line/binary,":17">>,#{<<"text">> => <<"a">>,<<"of">> => 17}},
        {<<"chat:",Line/binary,":01">>,#{<<"text">> => <<"a">>,<<"of">> => 2}},
        {<<"chat:",Line/binary,":1">>,#{<<"text">> => <<"a">>}},
        {<<"chat:",Line/binary,":1">>,#{<<"text">> => <<"a">>,<<"of">> => 1}},
        {<<"chat:",Line/binary>>,#{<<"text">> => <<"a">>,<<"level">> => <<"loud">>}},
        {<<"chat:",Line/binary>>,#{<<"text">> => binary:copy(<<"x">>,Max+1)}}]].

promises_are_about_their_author_and_observations_about_the_session_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),
    P=swarm_gossip_record:sign(C,Id,Key,{Id,<<"playback">>,facts(<<"Phone">>)},Now),
    ?assertMatch({ok,#{author := Id,subject := Id,topic := <<"playback">>}},swarm_gossip_record:check(P,Ctx,Now)),
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{binary:copy(<<"B">>,64),<<"playback">>,facts(<<"Phone">>)},Now)),
    O=swarm_gossip_record:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 2,<<"sum_ns">> => 9}},Now),
    ?assertMatch({ok,#{subject := Session}},swarm_gossip_record:check(O,Ctx,Now)),
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 0,<<"sum_ns">> => 9}},Now)).

promises_never_expire_and_observations_live_for_their_topic_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Years=now_ms()-3*365*24*3600*1000,
    Old=swarm_gossip_record:sign(C,Id,Key,{Id,<<"playback">>,facts(<<"Phone">>)},Years),
    ?assertMatch({ok,_},swarm_gossip_record:check(Old,Ctx,now_ms())),
    Batch=swarm_gossip_record:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 1,<<"sum_ns">> => 1}},now_ms()-200000),
    ?assertEqual(error,swarm_gossip_record:check(Batch,Ctx,now_ms())).

%% The invitation is the boundary (PLAN 4d): a record needs a join proof for
%% this Session and its author's signature.
foreign_or_forged_records_are_refused_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    P=swarm_gossip_record:sign(C,Id,Key,{Id,<<"playback">>,facts(<<"Phone">>)},now_ms()),
    {Stranger,StrangerKey}=device(),
    Uninvited=swarm_gossip_record:sign(C#{join := binary:copy(<<"0">>,128)},Stranger,StrangerKey,{Stranger,<<"playback">>,facts(<<"Phone">>)},now_ms()),
    ?assertEqual(error,swarm_gossip_record:check(Uninvited,Ctx,now_ms())),
    ?assertEqual(error,swarm_gossip_record:check(P,Ctx#{session := binary:copy(<<"B">>,32)},now_ms())),
    {_,Other}=device(),
    Forged=swarm_gossip_record:sign(C,Id,Other,{Id,<<"playback">>,facts(<<"Phone">>)},now_ms()),
    ?assertEqual(error,swarm_gossip_record:check(Forged,Ctx,now_ms())).

identical_delay_batches_are_sent_with_fresh_revisions_test() ->
    with_state(fun(S,_) ->
        Batch=#{<<"count">> => 10,<<"sum_ns">> => 3500000000},
        First=cast({make,session,<<"response">>,Batch},S),
        ?assertEqual(2,length(pushed())),
        Second=cast({make,session,<<"response">>,Batch},First),
        ?assertEqual(2,length(pushed())),
        [#{revision := Before}]=maps:values(maps:get(records,First)),
        [#{revision := After}]=maps:values(maps:get(records,Second)),
        ?assert(After>Before)
    end).

quiescence_records_live_until_the_two_minute_deadline_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),Expires=Now+120000,
    Prefixes=[{<<"collect_request:">>,#{<<"kind">> => <<"devices">>}},
              {<<"collect_answer:">>,#{<<"name">> => <<"Phone">>}},
              {<<"watch_graph:">>,#{<<"interval_ms">> => 10000}}],
    lists:foreach(fun({Prefix,Fields}) ->
        Topic= <<Prefix/binary,(binary:copy(<<"A">>,32))/binary>>,
        Value=Fields#{<<"expires_ms">> => Expires},
        Subject=case Prefix of <<"collect_answer:">> -> binary:copy(<<"B">>,64);<<"watch_graph:">> -> Id;_ -> Session end,
        Packet=swarm_gossip_record:sign(C,Id,Key,{Subject,Topic,Value},Now),
        ?assertMatch({ok,_},swarm_gossip_record:check(Packet,Ctx,Expires-1)),
        ?assertEqual(error,swarm_gossip_record:check(Packet,Ctx,Expires))
    end,Prefixes).

monitor_graph_blocks_fit_one_signed_gossip_record_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),Topic= <<"collect_answer:",(binary:copy(<<"A">>,32))/binary,":31">>,
    Value=#{<<"expires_ms">> => Now+2000,<<"data">> => binary:copy(<<255>>,720),<<"more">> => false},
    Packet=swarm_gossip_record:sign(C,Id,Key,{binary:copy(<<"B">>,64),Topic,Value},Now),
    ?assertMatch({ok,#{value := Value}},swarm_gossip_record:check(Packet,Ctx,Now)),
    ?assertEqual(error,swarm_gossip_record:check(Packet,Ctx,Now+2000)).

%% ---- Promising ----------------------------------------------------------------------
collection_replies_follow_the_request_route_only_test() -> collection_route(false).
collection_replies_reach_an_adjacent_collector_only_test() -> collection_route(true).
collection_route(Adjacent) ->
    {Monitor,MonitorKey}=device(),{Other,OtherKey}=device(),
    Previous=case Adjacent of true -> Monitor;false -> binary:copy(<<"C">>,64) end,
    with_state([Previous,Other],fun(S,{Session,InvKey,Ctx}) ->
        Id=binary:copy(<<"A">>,32),Expires=now_ms()+10000,
        RequestTopic= <<"collect_request:",Id/binary>>,AnswerTopic= <<"collect_answer:",Id/binary>>,
        MC=Ctx#{join => swarm_authentication:join(Session,Monitor,InvKey)},
        Request=swarm_gossip_record:sign(MC,Monitor,MonitorKey,{Session,RequestTopic,
            #{<<"kind">> => <<"devices">>,<<"expires_ms">> => Expires}},now_ms()),
        Ready=river(Previous,Request,S),
        ?assertEqual(1,length(pushed())),
        Value=#{<<"name">> => <<"Device">>,<<"expires_ms">> => Expires},
        Replied=cast({make,Monitor,AnswerTopic,Value},Ready),
        [{[Previous],Frame}]=pushed(),
        case Adjacent of
            true -> ?assertMatch(#{<<"kind">> := <<"control">>},Frame);
            false -> ?assertMatch(#{<<"kind">> := <<"relay">>},Frame)
        end,
        ?assertEqual(maps:get(records,Ready),maps:get(records,Replied)),
        %% An intermediate Device forwards one copy along the same route,
        %% without redistributing the answer to its other neighbours.
        OC=Ctx#{join => swarm_authentication:join(Session,Other,InvKey)},
        Packet=swarm_gossip_record:sign(OC,Other,OtherKey,{Monitor,AnswerTopic,Value},now_ms()),
        Wire=seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(Monitor)},
                    <<"message">> => #{<<"kind">> => <<"control">>,<<"record">> => {bytes,Packet}}}),
        {noreply,_}=info({datagram,Other,Wire},Replied),
        ?assertEqual({ok,Other},swarm_gossip_heard:way(Other)),
        ?assertEqual(1,length(pushed())),?assertEqual(none,sent()),
        ?assertMatch(#{sent := 3,received := 2,sent_bytes := B,received_bytes := R} when B>0 andalso R>0,
                     swarm_gossip_heard:transport_stats()),
        _=river(Previous,Request,Ready),
        ?assertEqual([],pushed()),
        %% A duplicate is counted as another arrival even though it is not
        %% delivered or forwarded as a new record.
        ?assertMatch(#{received := 3},swarm_gossip_heard:transport_stats()),
        _=cast({make,Monitor,<<"collect_answer:",(binary:copy(<<"D">>,32))/binary>>,Value},Ready),
        ?assertEqual([],pushed()),?assertEqual(none,sent())
    end).

watch_replies_follow_the_watch_route_whatever_its_revision_test() ->
    {Monitor,MonitorKey}=device(),
    Previous=binary:copy(<<"C">>,64),
    with_state([Previous],fun(S,{Session,InvKey,Ctx}) ->
        Id=binary:copy(<<"A">>,32),Expires=now_ms()+10000,
        MC=Ctx#{join => swarm_authentication:join(Session,Monitor,InvKey)},
        Request=swarm_gossip_record:sign(MC,Monitor,MonitorKey,{Monitor,<<"watch_graph:",Id/binary>>,
            #{<<"interval_ms">> => 5000,<<"expires_ms">> => Expires}},now_ms()),
        Ready=river(Previous,Request,S),
        _=pushed(),
        %% A renewal this Device has not heard yet carries a later deadline.
        Value=#{<<"name">> => <<"Device">>,<<"expires_ms">> => Expires+5000},
        Replied=cast({make,Monitor,<<"collect_answer:",Id/binary>>,Value},Ready),
        ?assertMatch([{[Previous],#{<<"kind">> := <<"relay">>}}],pushed()),
        ?assertEqual(maps:get(records,Ready),maps:get(records,Replied))
    end).

a_promise_is_signed_once_per_change_and_pushed_once_to_each_neighbour_test() ->
    with_state(fun(S,_) ->
        S1=cast({make,self,<<"playback">>,facts(<<"Phone">>)},S),
        [#{revision := R1}]=maps:values(maps:get(records,S1)),
        ?assertEqual([{[<<"B">>],<<"neighbour">>},{[<<"C">>],<<"neighbour">>}],
                     lists:sort([{P,Kind} || {P,#{<<"kind">> := Kind}} <- pushed()])),
        %% The same promise again changes nothing.
        ?assertEqual(S1,cast({make,self,<<"playback">>,facts(<<"Phone">>)},S1)),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent()),
        S2=cast({make,self,<<"playback">>,facts(<<"Studio">>)},S1),
        [#{revision := R2,value := #{<<"failed">> := true}}]=maps:values(maps:get(records,S2)),
        ?assert(R2>R1),
        ?assertEqual(2,length(pushed()))
    end).

%% The digest covers river records only: what neighbours alone hear still needs
%% handing to each new link, or a late joiner never learns it.
a_new_link_gets_neighbour_promises_even_after_its_digest_test() ->
    with_state(fun(S,_) ->
        Made=cast({make,self,<<"playback">>,facts(<<"Phone">>)},S),
        _=pushed(),
        {noreply,_}=info({greet,<<"C">>},Made#{greeting := #{}}),
        ?assertMatch({<<"C">>,#{<<"kind">> := <<"neighbour">>}},udp()),
        ?assertEqual(none,udp())
    end).

a_new_chat_line_goes_to_all_eight_neighbours_once_test() ->
    Peers=[integer_to_binary(N) || N <- lists:seq(1,8)],
    with_state(Peers,fun(S,_) ->
        Topic= <<"chat:",(binary:copy(<<"1">>,32))/binary>>,
        Value=#{<<"text">> => binary:copy(<<"a">>,800)},
        S1=cast({make,session,Topic,Value},S),
        Sent=pushed(),
        ?assertEqual(Peers,lists:sort([Peer || {[Peer],_} <- Sent])),
        [Packet]=lists:usort([P || {_,#{<<"record">> := P}} <- Sent]),
        ?assert(byte_size(seal(#{<<"kind">> => <<"river">>,<<"record">> => {bytes,Packet}}))=<1200),
        ?assertEqual(S1,cast({make,session,Topic,Value},S1)),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent())
    end).

river_never_goes_through_reception_even_without_paths_test() ->
    with_state(fun(S,_) ->
        ets:delete_all_objects(swarm_direct_path),
        _=cast({make,session,<<"session_name">>,#{<<"name">> => <<"Quiet">>}},S),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent())
    end).

%% A direct record (stream setup, answer blocks) goes to its subject alone and
%% is kept by neither side: no neighbour gets it.
a_direct_record_goes_only_to_its_subject_and_is_not_kept_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        Far=binary:copy(<<"D">>,64),
        S1=cast({direct,Far,<<"listen:music">>,null},S#{peers := []}),
        {Far,#{<<"kind">> := <<"control">>,<<"record">> := Out}}=sent(),
        ?assertEqual(maps:get(records,S),maps:get(records,S1)),
        %% Coming in: handed over to its subject, not stored.
        {A,AKey,C}=signer(Session,InvKey,Ctx),
        Packet=swarm_gossip_record:sign(C,A,AKey,{maps:get(id,S),<<"stream:music">>,
            #{<<"attempt">> => binary:copy(<<"A">>,32),<<"refused">> => <<"closed">>}},now_ms()),
        Receiver=self(),true=register(ba_stream_host,Receiver),
        try
            S2=target(A,Packet,S1),
            ?assertEqual(maps:get(records,S1),maps:get(records,S2)),
            receive {stream_setup,A,_,{stream,<<"music">>,#{<<"refused">> := <<"closed">>}}} -> ok
            after 1000 -> error(not_delivered) end,
            Flow=ba_stream_format:flow(binary:copy(<<"A">>,32),true),
            Hold=swarm_gossip_record:sign(C,A,AKey,{maps:get(id,S),<<"flow:music">>,Flow},now_ms()),
            S3=target(A,Hold,S2),
            ?assertEqual(maps:get(records,S2),maps:get(records,S3)),
            receive {stream_setup,A,_,{flow,<<"music">>,Flow}} -> ok
            after 1000 -> error(hold_not_delivered) end,
            Observation=ba_stream_format:observation(binary:copy(<<"A">>,32),duplicate),
            Packet2=swarm_gossip_record:sign(C,A,AKey,{maps:get(id,S),<<"observation:music">>,Observation},now_ms()),
            S4=target(A,Packet2,S3),
            ?assertEqual(maps:get(records,S3),maps:get(records,S4)),
            receive {stream_setup,A,_,{observation,<<"music">>,Observation}} -> ok
            after 1000 -> error(observation_not_delivered) end,
            ?assert(is_binary(Out))
        after unregister(ba_stream_host) end
    end).

one_search_reaches_multiple_neighbours_and_notifies_each_once_test() ->
    with_session(fun(#{id := Id}=S,{Session,InvKey,Ctx}) ->
        {Origin,Key,C}=signer(Session,InvKey,Ctx), Search=binary:copy(<<"A">>,32),
        Topic= <<"neighbour_search:",Search/binary>>,
        Record=swarm_gossip_record:sign(C,Origin,Key,{Origin,Topic,true},now_ms()),
        Frame=seal(#{<<"kind">> => <<"introduce">>,<<"record">> => {bytes,Record},<<"hops">> => 3}),
        {noreply,Seen}=info({datagram,Origin,Frame},S),
        %% The seed forwards over both links. Relays can respond and still
        %% pass on the signed request with one fewer hop.
        Sent=[udp(),udp()],
        ?assertEqual([<<"B">>,<<"C">>],lists:sort([To || {To,#{<<"record">> := R,<<"hops">> := 2}} <- Sent,R=:=Record])),
        ?assertEqual(none,session_event()),
        Fresh=swarm_gossip_record:sign(C,Origin,Key,{Origin,Topic,true},now_ms()),
        Relayed=seal(#{<<"kind">> => <<"introduce">>,<<"record">> => {bytes,Fresh},<<"hops">> => 2}),
        {noreply,Answered}=info({datagram,<<"B">>,Relayed},S),
        ?assertEqual({introduction,Origin,Search},session_event()),
        ?assertMatch({<<"C">>,#{<<"record">> := Fresh,<<"hops">> := 1}},udp()),
        {noreply,Answered}=info({datagram,<<"C">>,Frame},Answered),
        ?assertEqual(none,session_event()),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent()),
        ?assertEqual(#{ {Origin,Search} => true},maps:get(introductions,Seen)),
        ?assert(Origin=/=Id)
    end).

callbacks_send_ice_setup_directly_to_the_searching_device_test() ->
    with_session(fun(#{id := Id}=S,{Session,InvKey,Ctx}) ->
        {Peer,Key,C}=signer(Session,InvKey,Ctx),Search=binary:copy(<<"A">>,32),
        Value=#{<<"ufrag">> => <<"callback">>,<<"pwd">> => <<"password">>,
                <<"candidates">> => #{},<<"to">> => null},
        Topic= <<"neighbour_callback:",Search/binary>>,
        _=cast({path,Peer,Value,Search},S),
        {Peer,#{<<"kind">> := <<"control">>,<<"record">> := Out}}=sent(),
        ?assertMatch({ok,#{author := Id,subject := Peer,topic := Topic,value := Value}},
                     swarm_gossip_record:check(Out,Ctx,now_ms())),
        Packet=swarm_gossip_record:sign(C,Peer,Key,{Id,Topic,Value},now_ms()),
        ?assertEqual(S,target(Peer,Packet,S)),
        ?assertEqual({neighbour_callback,Peer,Search,Value},session_event()),
        ?assertEqual(none,udp())
    end).

shared_setting_reads_agree_on_revision_and_author_test() ->
    with_state(fun(_,{Session,_,_}) ->
        Topic= <<"session_name">>,
        Put=fun(Author,Rev,Name) ->
            R=swarm_gossip_record:new(Author,Session,Topic,#{<<"name">> => Name},Rev),
            ets:insert(swarm_gossip,{{Author,Session,Topic},R#{packet => <<"private">>}})
        end,
        Put(<<"A">>,2,<<"new">>),Put(<<"B">>,1,<<"old">>),
        ?assertEqual(#{Session => #{<<"name">> => <<"new">>}},swarm_gossip:values(Topic)),
        Put(<<"B">>,2,<<"tie">>),
        #{author := <<"B">>,value := Winner}=swarm_gossip:newest(Session,Topic),
        ?assertEqual(#{Session => Winner},swarm_gossip:values(Topic)),
        ?assertEqual([4,4],[map_size(R) || R <- swarm_gossip:records(Topic)])
    end).

not_kept_decides_with_time_about_the_current_revision_test() ->
    Now=1000000,Old=Now-45000,
    Kept=fun(K,Rev,At) -> #{author => <<"x">>,revision => At,value => #{<<"kept">> => K,<<"revision">> => Rev}} end,
    ?assert(swarm_gossip:lapsed(5,[Kept(false,5,Old)],Now)),
    ?assertNot(swarm_gossip:lapsed(5,[Kept(false,5,Old+1)],Now)),
    %% The author's newer revision cancels it.
    ?assertNot(swarm_gossip:lapsed(6,[Kept(false,5,Old)],Now)),
    %% A newer "kept" cancels it; an older one does not.
    ?assertNot(swarm_gossip:lapsed(5,[Kept(false,5,Old),Kept(true,5,Old+1)],Now)),
    ?assert(swarm_gossip:lapsed(5,[Kept(true,5,Old-1),Kept(false,5,Old)],Now)),
    ?assertNot(swarm_gossip:lapsed(5,[Kept(false,5,Old),Kept(true,5,Old)],Now)),
    ?assert(swarm_gossip:lapsed(5,[Kept(true,5,Old),Kept(false,5,Old)],Now)),
    ?assertNot(swarm_gossip:lapsed(5,[],Now)).

only_promises_can_be_observed_as_kept_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Other=binary:copy(<<"B">>,64),V=#{<<"kept">> => false,<<"revision">> => 1},
    ?assertMatch({ok,#{subject := Other}},swarm_gossip_record:check(
        swarm_gossip_record:sign(C,Id,Key,{Other,<<"kept:publication:microphone">>,V},now_ms()),Ctx,now_ms())),
    [?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Other,T,V},now_ms()))
        || T <- [<<"kept:response">>,<<"kept:chat:",(binary:copy(<<"1">>,32))/binary>>,<<"kept:kept:device">>,<<"kept:unknown">>]].

renewing_a_promise_answers_not_kept_about_its_current_revision_test() ->
    with_state(fun(S,_) ->
        #{id := Id}=S,
        Topic= <<"publication:microphone">>,Value=#{<<"offer">> => null,<<"refresh_levels">> => false},
        S1=cast({make,self,Topic,Value},S),_=pushed(),
        #{revision := R1}=maps:get({Id,Id,Topic},maps:get(records,S1)),
        %% About an older revision: answered already.
        ?assertEqual(S1,cast({renew,Topic,R1-1},S1)),
        S2=cast({renew,Topic,R1},S1),
        #{revision := R2,value := Value}=maps:get({Id,Id,Topic},maps:get(records,S2)),
        ?assert(R2>R1),
        ?assertEqual(2,length(pushed()))
    end).

not_kept_is_kept_by_every_device_and_reaches_only_the_keeper_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        #{id := Id}=S,
        {Observer,Key,C}=signer(Session,InvKey,Ctx),
        NotKept=fun(Subject) ->
            swarm_gossip_record:sign(C,Observer,Key,{Subject,<<"kept:publication:microphone">>,#{<<"kept">> => false,<<"revision">> => 7}},now_ms())
        end,
        true=register(ba_stream_host,self()),
        try
            _=river(<<"B">>,NotKept(Id),S),
            receive {not_kept,<<"microphone">>,7} -> ok after 1000 -> error(keeper_not_told) end,
            Other=binary:copy(<<"B">>,64),
            _=river(<<"B">>,NotKept(Other),S),
            ?assertMatch([#{author := Observer,value := #{<<"kept">> := false}}],
                swarm_gossip:about(Other,<<"kept:publication:microphone">>)),
            receive {not_kept,_,_}=M -> error({unexpected,M}) after 50 -> ok end
        after unregister(ba_stream_host) end
    end).

silence_requires_on_air_even_with_grant_test() ->
    S=#{state => authorized,held => [<<"grant">>]},
    ?assertEqual({reply,{error,on_air_required},S},swarm_membership:handle_call({silence,<<"all">>},undefined,S)).

silence_is_live_and_delivered_once_test() ->
    with_session(fun(S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"silence:all">>,Now=now_ms(),
        Packet=swarm_gossip_record:sign(C,Author,Key,{Author,Topic,true},Now),
        ?assertEqual(immediate,swarm_gossip_record:priority(swarm_gossip_record:topic(Topic))),
        ?assertNot(swarm_gossip_record:alive(Topic,Now,Now+10000)),
        S1=river(<<"B">>,Packet,S),
        ?assertEqual({silence,Author,<<"all">>},session_event()),
        _=river(<<"C">>,Packet,S1),
        ?assertEqual(none,session_event()),
        ?assertEqual({error,invalid_silence_target},ba_session_policy:silence(<<"other">>))
    end).

inspector_reads_broadcast_without_stream_host_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Publisher,Key,C}=signer(Session,InvKey,Ctx),
        Source=ba_stream_payload:broadcast_source(),Topic= <<"publication:",Source/binary>>,
        Channel=#{sample_rate => 48000,channel_count => 2,clock => <<"clock">>},
        Offer=ba_stream_format:offer(Source,binary:copy(<<"A">>,32),
            #{name => <<"Music">>,paused => false,profiles => #{channel => Channel}}),
        Announce=fun(Wire,Revision,State) ->
            Value=#{<<"offer">> => Wire,<<"refresh_levels">> => false},
            river(<<"B">>,swarm_gossip_record:sign(C,Publisher,Key,{Publisher,Topic,Value},Revision),State)
        end,
        Rev=now_ms(),Live=Announce(Offer,Rev,S),
        ?assert(ba_stream_host:broadcast_announced([Publisher])),
        ?assertNot(ba_stream_host:broadcast_announced([])),
        _=Announce(Offer#{<<"paused">> := true},Rev+1,Live),
        ?assertNot(ba_stream_host:broadcast_announced([Publisher]))
    end).

%% Both locally signed and incoming observations wake audio, including a
%% positive observation (which cancels a pending lapse).
audio_observations_are_visible_to_receivers_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Publisher,Key,C}=signer(Session,InvKey,Ctx),Topic= <<"publication:music">>,
        Observation= <<"kept:",Topic/binary>>,Rev=now_ms()-50000,
        Promise=swarm_gossip_record:sign(C,Publisher,Key,{Publisher,Topic,#{<<"offer">> => null,<<"refresh_levels">> => false}},Rev),
        Promised=river(<<"B">>,Promise,S),
        true=register(ba_stream_host,self()),
        try
            _=cast({replay,<<"publication:">>},Promised),
            receive {publication,Publisher,#{<<"revision">> := Rev}} -> ok after 1000 -> error(no_replay) end,
            Seen=cast({make,Publisher,Observation,#{<<"kept">> => false,<<"revision">> => Rev}},Promised),
            receive {publication_observed,Publisher,<<"music">>} -> ok after 1000 -> error(no_local_event) end,
            ?assert(is_integer(swarm_gossip:lapse_delay(Publisher,Topic,Rev))),
            {Observer,ObserverKey,OC}=signer(Session,InvKey,Ctx),
            #{revision := ObservedAt}=maps:get({maps:get(id,S),Publisher,Observation},maps:get(records,Seen)),
            Kept=swarm_gossip_record:sign(OC,Observer,ObserverKey,{Publisher,Observation,
                #{<<"kept">> => true,<<"revision">> => Rev}},ObservedAt+1),
            _=river(<<"B">>,Kept,Seen),
            receive {publication_observed,Publisher,<<"music">>} -> ok after 1000 -> error(no_remote_event) end,
            ?assertEqual(undefined,swarm_gossip:lapse_delay(Publisher,Topic,Rev))
        after unregister(ba_stream_host) end
    end).

%% A record crosses a second hop as data, not a notification. A duplicate
%% from a different path cannot start another wave, and an older promise
%% cannot replace the newest revision.
forward_once_to_the_other_neighbours_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),Now=now_ms(),
        Old=swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"session_name">>,#{<<"name">> => <<"Old">>}},Now-10),
        New=swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"session_name">>,#{<<"name">> => <<"New">>}},Now),
        S1=river(<<"B">>,New,S),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"river">>,<<"record">> => New}}],pushed()),
        ?assertMatch(#{Session := #{<<"name">> := <<"New">>}},swarm_gossip:values(<<"session_name">>)),
        S2=river(<<"C">>,New,S1),S3=river(<<"C">>,Old,S2),
        ?assertEqual(maps:get(records,S1),maps:get(records,S3)),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent())
    end).

fingerprint(Packet) -> binary:part(crypto:hash(sha256,Packet),0,16).

a_duplicate_prunes_its_sender_and_that_neighbour_then_hears_fingerprints_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),Now=now_ms(),
        Sign=fun(Name,At) -> swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"session_name">>,#{<<"name">> => Name}},At) end,
        First=Sign(<<"One">>,Now-10),Second=Sign(<<"Two">>,Now),
        S1=river(<<"B">>,First,S),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"river">>,<<"record">> => First}}],pushed()),
        %% The same record again, from C: C is told to send this author's records as fingerprints.
        S2=river(<<"C">>,First,S1),
        ?assertEqual(none,udp()),
        {noreply,S3}=info(flush_outbox,S2),
        Author=binary:decode_hex(Other),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"prune">>,<<"record">> => Author}}],pushed()),
        %% B now prunes this Device the same way: a newer record from B reaches C only as a fingerprint.
        S4=input(udp,<<"B">>,<<"prune">>,Author,S3),
        ?assertEqual([<<"B">>],swarm_gossip_tree:lazy(Other,maps:get(tree,S4))),
        S5=input(udp,<<"C">>,<<"prune">>,Author,S4),
        S6=river(<<"B">>,Second,S5),
        ?assertEqual(none,udp()),
        {noreply,_}=info(flush_outbox,S6),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"announce">>,<<"record">> => fingerprint(Second)}}],pushed())
    end).

asking_for_a_record_makes_its_authors_records_full_again_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        New=swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"session_name">>,#{<<"name">> => <<"New">>}},now_ms()),
        Author=binary:decode_hex(Other),
        S1=input(udp,<<"C">>,<<"prune">>,Author,river(<<"B">>,New,S)),
        _=pushed(),
        ?assertEqual([<<"C">>],swarm_gossip_tree:lazy(Other,maps:get(tree,S1))),
        S2=input(udp,<<"C">>,<<"want">>,fingerprint(New),S1),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"river">>,<<"record">> => New}}],pushed()),
        ?assertEqual([],swarm_gossip_tree:lazy(Other,maps:get(tree,S2)))
    end).

an_announced_record_is_asked_for_only_if_it_has_not_arrived_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        New=swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"session_name">>,#{<<"name">> => <<"New">>}},now_ms()),
        Fp=fingerprint(New),
        Announced=input(udp,<<"B">>,<<"announce">>,Fp,S),
        ?assertEqual(#{Fp => <<"B">>},maps:get(waiting,Announced)),
        {noreply,Asked}=info({graft,Fp},Announced),
        ?assertEqual({<<"B">>,#{<<"kind">> => <<"want">>,<<"record">> => Fp}},udp()),
        ?assertEqual(#{},maps:get(waiting,Asked)),
        %% Arrived first: nothing to ask, nothing waiting.
        Arrived=river(<<"C">>,New,S),
        _=pushed(),
        ?assertEqual(#{},maps:get(waiting,input(udp,<<"B">>,<<"announce">>,Fp,Arrived)))
    end).

%% A delay summary is a small map, not a run of 16-byte fingerprints: the receiver must still hear it.
a_delay_summary_is_heard_from_a_neighbour_whatever_its_length_test() ->
    with_state(fun(S,_) ->
        Summary=swarm_cose:encode(swarm_fold:to_wire(swarm_fold:batch(4,1000,9))),
        ?assertNotEqual(0,byte_size(Summary) rem 16),
        ?assertEqual(maps:get(rejected,S),maps:get(rejected,input(udp,<<"B">>,<<"fold">>,Summary,S))),
        %% Too large, or from nobody connected, is not heard.
        ?assertEqual(maps:get(rejected,S)+1,maps:get(rejected,input(udp,<<"B">>,<<"fold">>,binary:copy(<<0>>,272),S))),
        ?assertEqual(maps:get(rejected,S)+1,maps:get(rejected,input(udp,<<"Stranger">>,<<"fold">>,Summary,S)))
    end).

a_rating_reaches_only_a_direct_neighbour_and_only_when_valid_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Peer,Key,C}=signer(Session,InvKey,Ctx),
        Rating=#{<<"availability">> => 0,<<"delay">> => 1},
        Packet=swarm_gossip_record:sign(C,Peer,Key,{Peer,<<"rating">>,Rating},now_ms()),
        ?assertError(_,swarm_gossip_record:sign(C,Peer,Key,{Peer,<<"rating">>,#{<<"availability">> => 7}},now_ms())),
        ets:insert(swarm_direct_path,{Peer,self()}),
        Relayed=input(udp,<<"B">>,<<"neighbour">>,Packet,S),
        ?assertEqual(#{},swarm_gossip:values(<<"rating">>)),
        Accepted=input(udp,Peer,<<"neighbour">>,Packet,Relayed),
        #{availability := idle,availability_ms_ago := Age}=swarm_peer_metrics:get(Peer),
        ?assert(is_integer(Age) andalso Age>=0),
        K={Peer,Peer,<<"rating">>},
        [{_,Record}]=ets:lookup(swarm_gossip,K),
        ets:insert(swarm_gossip,{K,Record#{received_ms := erlang:monotonic_time(millisecond)-40000}}),
        _=input(udp,Peer,<<"neighbour">>,Packet,Accepted),
        #{availability_ms_ago := Old}=swarm_peer_metrics:get(Peer),
        ?assert(is_integer(Old) andalso Old>=40000),
        ?assertEqual(#{Peer => Rating},swarm_gossip:values(<<"rating">>))
    end).

departure_stops_at_neighbour_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Peer,Key,C}=signer(Session,InvKey,Ctx),
        Sign=fun(V) -> swarm_gossip_record:sign(C,Peer,Key,{Peer,<<"here">>,V},now_ms()) end,
        ?assertError(function_clause,Sign(true)),
        Packet=Sign(false),
        ets:insert(swarm_direct_path,{Peer,self()}),
        true=register(swarm_membership,self()),
        try
            Direct=input(udp,Peer,<<"neighbour">>,Packet,S),
            receive {departed,Peer} -> ok after 200 -> error(no_departure) end,
            ?assertEqual(#{},maps:get(records,Direct)),
            ?assertEqual(1,maps:get(rejected,river(Peer,Packet,Direct))),
            {noreply,Greeting}=info({path_connected,<<"C">>},Direct),
            ?assertMatch({<<"C">>,#{<<"kind">> := <<"digest">>}},udp()),
            {noreply,_}=info({greet,<<"C">>},Greeting),
            ?assertEqual(none,udp())
        after unregister(swarm_membership) end
    end).

gossip_measurement_counts_duplicate_without_forwarding_again_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Peer,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"chat:",(binary:copy(<<"A">>,32))/binary>>,
        Packet=swarm_gossip_record:sign(C,Peer,Key,{Session,Topic,#{<<"text">> => <<"private">>}},now_ms()),
        true=register(swarm_measurements,self()),
        Table=ets:new(swarm_measurements,[named_table,protected]),
        ets:insert(Table,{active,self(),1}),
        try
            S1=river(<<"B">>,Packet,S),
            _=river(<<"C">>,Packet,S1),
            Rows=[V || {'$gen_cast',{record,1,<<"gossip.record">>,V,_}} <- element(2,process_info(self(),messages))],
            Expected=#{topic => <<"chat">>,scope => <<"river">>,copies => 1,bytes => byte_size(Packet),
                       fingerprint => binary:encode_hex(swarm_gossip_river:fingerprint(Packet))},
            ?assertEqual([Expected#{action => A} || A <- [forwarded,received,duplicate]],Rows)
        after ets:delete(Table),unregister(swarm_measurements),flush() end
    end).

neighbour_records_are_kept_only_on_the_authors_direct_link_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Peer,Key,C}=signer(Session,InvKey,Ctx), Facts=facts(<<"Direct neighbour">>),
        Packet=swarm_gossip_record:sign(C,Peer,Key,{Peer,<<"playback">>,Facts},now_ms()),
        ets:insert(swarm_direct_path,{Peer,self()}),
        Relayed=input(udp,<<"B">>,<<"neighbour">>,Packet,S),
        River=river(Peer,Packet,Relayed),
        ?assertEqual(#{},swarm_gossip:values(<<"playback">>)),
        ?assertEqual(2,maps:get(rejected,River)),
        Direct=input(udp,Peer,<<"neighbour">>,Packet,River),
        ?assertEqual(#{Peer => Facts},swarm_gossip:values(<<"playback">>)),
        ?assertMatch(#{Peer := #{state := last_message}},swarm_gossip_heard:connections()),
        %% Last-message history survives link loss; neighbour facts do not.
        At=erlang:monotonic_time(millisecond)-35000,
        ets:insert(swarm_gossip,{{message,Peer},{At,direct}}),
        {noreply,Greeting}=info({path_connected,<<"C">>},Direct),
        ?assertMatch({<<"C">>,#{<<"kind">> := <<"digest">>}},udp()),
        {noreply,_}=info({greet,<<"C">>},Greeting),
        ?assertEqual(none,udp()),
        ets:delete(swarm_direct_path,Peer),
        _=cast({path_closed,Peer},Direct),
        ?assertEqual(#{},swarm_gossip:values(<<"playback">>)),
        ?assertEqual(#{},swarm_gossip_heard:heard()),
        ?assertMatch(#{Peer := #{state := last_message,age_seconds := 35}},swarm_gossip_heard:connections())
    end).

gossip_connection_uses_a_25_second_boundary_test() ->
    ?assertEqual(#{state => connected,route => direct},swarm_gossip_heard:connection(25000,direct)),
    ?assertEqual(#{state => connected,route => server},swarm_gossip_heard:connection(25000,server)),
    ?assertEqual(#{state => last_message,age_seconds => 25},swarm_gossip_heard:connection(25001,direct)),
    ?assertEqual(#{state => last_message,age_seconds => 35},swarm_gossip_heard:connection(35000,server)),
    ?assertEqual(#{state => last_message,age_seconds => 0},swarm_gossip_heard:connection(0,unknown)).

invalid_gossip_does_not_refresh_connection_test() ->
    with_state(fun(S,_) ->
        {noreply,_}=info({datagram,<<"B">>,<<"invalid">>},S),
        ?assertEqual(#{},swarm_gossip_heard:connections()),
        ?assertEqual(#{},swarm_gossip_heard:device_activity()),
        %% Queuing an outbound datagram has no delivery acknowledgement.
        _=swarm_direct_path:send(<<"B">>,<<"outbound">>),
        ?assertEqual(#{},swarm_gossip_heard:connections())
    end).

device_activity_uses_contact_and_signed_river_revision_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Peer= <<"B">>,
        Topic= <<"chat:",(binary:copy(<<"3">>,32))/binary>>,
        Sign=fun(Rev) -> swarm_gossip_record:sign(C,Author,Key,{Session,Topic,#{<<"text">> => <<"river">>}},Rev) end,
        Old=Sign(now_ms()-61000),
        S1=river(Peer,Old,S),
        ?assertEqual(#{Peer => recent,Author => stale},swarm_gossip_heard:device_activity()),
        S2=river(Peer,Old,S1),
        ?assertEqual(stale,maps:get(Author,swarm_gossip_heard:device_activity())),
        S3=river(Peer,Sign(now_ms()-15000),S2),
        ?assertEqual(aging,maps:get(Author,swarm_gossip_heard:device_activity())),
        _=river(Peer,Sign(now_ms()),S3),
        ?assertEqual(recent,maps:get(Author,swarm_gossip_heard:device_activity()))
    end).

monitor_trace_keeps_new_incoming_gossip_in_arrival_order_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"chat:",(binary:copy(<<"3">>,32))/binary>>,
        Now=now_ms(),
        Sign=fun(Rev,Text) -> swarm_gossip_record:sign(C,Author,Key,{Session,Topic,#{<<"text">> => Text}},Rev) end,
        First=Sign(Now-4,<<"one">>),
        S1=river(<<"B">>,First,S),
        S2=river(<<"C">>,First,S1),
        S3=river(<<"B">>,Sign(Now-5,<<"stale">>),S2),
        S4=cast({make,self,<<"here">>,false},S3),
        ?assertEqual([<<"one">>],swarm_gossip_heard:recent_trace()),
        S5=lists:foldl(fun({Rev,Text},Acc) -> river(<<"B">>,Sign(Rev,Text),Acc) end,S4,
                     lists:zip(lists:seq(Now-3,Now),[<<"two">>,<<"three">>,<<"four">>,<<"five">>])),
        ?assertEqual([<<"two">>,<<"three">>,<<"four">>,<<"five">>],swarm_gossip_heard:recent_trace()),
        {noreply,_}=info({datagram,<<"B">>,<<"invalid">>},S5),
        ?assertEqual(#{received => 5,last_second => 5,rejected => 1},swarm_gossip_heard:trace_stats()),
        [ets:insert(swarm_gossip,{Bucket,At-1000,Count}) ||
            {Bucket,At,Count} <- ets:match_object(swarm_gossip,{{trace_ms,'_'},'_','_'})],
        ?assertEqual(#{received => 5,last_second => 0,rejected => 1},swarm_gossip_heard:trace_stats())
    end).

monitor_trace_shows_an_ephemeral_record_once_test() ->
    with_state(fun(#{id := Self}=S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"answer:",(binary:copy(<<"A">>,32))/binary,":0">>,
        Value=#{<<"data">> => <<"result">>,<<"more">> => false},
        Packet=swarm_gossip_record:sign(C,Author,Key,{Self,Topic,Value},now_ms()),
        S1=target(<<"B">>,Packet,S),
        _=target(<<"C">>,Packet,S1),
        ?assertEqual([Topic],swarm_gossip_heard:recent_trace())
    end).

an_introduction_path_does_not_receive_river_traffic_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"chat:",(binary:copy(<<"2">>,32))/binary>>,
        Packet=swarm_gossip_record:sign(C,Author,Key,{Session,Topic,#{<<"text">> => <<"late">>}},now_ms()),
        ets:delete(swarm_direct_path,{neighbour,<<"C">>}),
        ?assert(swarm_direct_path:connected(<<"C">>)),
        _=river(<<"B">>,Packet,S),
        ?assertEqual(none,udp())
    end).

selective_forwarding_test() ->
    Id=binary:copy(<<"1">>,32),
    selective_forwarding(<<"chat:",Id/binary>>,#{<<"text">> => <<"hello">>}),
    selective_forwarding(<<"collect_request:",Id/binary>>,#{<<"kind">> => <<"devices">>,<<"expires_ms">> => now_ms()+10000}).

selective_forwarding(Topic,Value) ->
    {Author,Key}=device(),
    with_state([Author,<<"B">>,<<"C">>,<<"D">>,<<"E">>,<<"F">>],fun(S,{Session,InvKey,Ctx}) ->
        C=Ctx#{join => swarm_authentication:join(Session,Author,InvKey)},
        Packet=swarm_gossip_record:sign(C,Author,Key,{Session,Topic,Value},now_ms()),
        S1=river(<<"B">>,Packet,S),
        #{deferred := #{Packet := [Heard,Silent]}}=S1,
        {First,_}=udp(),{Second,_}=udp(),
        ?assertEqual(lists:sort([<<"C">>,<<"D">>,<<"E">>,<<"F">>]),
                     lists:sort([First,Second,Heard,Silent])),
        S2=river(Heard,Packet,S1),
        receive {forward,Packet}=Event ->
            {noreply,#{deferred := Pending}}=info(Event,S2),
            ?assertEqual(#{},Pending)
        after 500 -> error(missing_forward) end,
        ?assertMatch({Silent,#{<<"record">> := Packet}},udp()),
        ?assertEqual(none,udp())
    end).

chat_is_forwarded_by_an_intermediate_device_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Author,Key,C}=signer(Session,InvKey,Ctx),
        Topic= <<"chat:",(binary:copy(<<"1">>,32))/binary>>,
        Packet=swarm_gossip_record:sign(C,Author,Key,{Session,Topic,#{<<"text">> => <<"river">>}},now_ms()),
        S1=river(<<"B">>,Packet,S),
        {<<"C">>,#{<<"kind">> := <<"river">>,<<"record">> := Packet}}=udp(),
        Rejected=input(reception,<<"C">>,<<"river">>,Packet,S),
        ?assertEqual(1,maps:get(rejected,Rejected)),
        ?assertEqual(#{},maps:get(records,Rejected)),
        ?assertEqual(1,map_size(maps:get(records,S1))),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent())
    end).

expired_observations_are_not_visible_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Batch=swarm_gossip_record:sign(OC,Other,OKey,{Session,<<"response">>,#{<<"count">> => 1,<<"sum_ns">> => 1}},now_ms()),
        S1=river(<<"B">>,Batch,S),
        ?assertEqual(1,map_size(maps:get(records,S1))),
        %% Age the stored observation without racing the expiry boundary.
        [{Key,Record}]=maps:to_list(maps:get(records,S1)),
        ?assertEqual(1,length(swarm_gossip:about(Session,<<"response">>))),
        true=ets:insert(swarm_gossip,{Key,Record#{revision := now_ms()-160001}}),
        ?assertEqual(#{},swarm_gossip:values(<<"response">>)),
        ?assertEqual([],swarm_gossip:about(Session,<<"response">>))
    end).

%% A promise made before the Session is known is made once the view arrives.
promises_wait_for_the_session_test() ->
    with_state(fun(S,_) ->
        Early=cast({make,self,<<"playback">>,facts(<<"Phone">>)},S#{context := undefined}),
        ?assertEqual(#{},maps:get(records,Early)),
        #{context := #{session := Session,invitation := Inv,join := Join}}=S,
        Ready=cast({view,#{session => Session,invitation => Inv,join => Join,neighbours => [],envelope => get(envelope)}},Early),
        ?assertMatch([#{value := #{<<"failed">> := false}}],maps:values(maps:get(records,Ready)))
    end).

%% A read travels as a record addressed to one Device: its subject is sent,
%% it is never the author, and only reads are accepted.
%% Drive three gossip states with real signatures and the real reads server.
%% The test supplies the links and C's local capabilities.
swarm_capabilities_via_one_relay_test() -> capabilities_read(connected).
swarm_retry_after_relay_loss_test() -> capabilities_read(disconnected).

%% Both A and a relay are reachable. A missing route must not use either
%% fallback, even when a fresh answer block outlives the read that caused it.
compact_expired_answer_test() ->
    {A,_}=device(),{B,_}=device(),
    with_state([A,B],fun(#{id := C,context := Ctx,private := CK}=S,_) ->
        Id=swarm_hex:random(16),Topic= <<"answer:",Id/binary,":0">>,
        Block=#{<<"data">> => <<"late">>,<<"more">> => false},
        Packet=swarm_gossip_record:sign(Ctx,C,CK,{A,Topic,Block},now_ms()),
        Key={A,C,<<"request:",Id/binary>>},
        Now=now_ms(),
        {accepted,{_,Ref}=Routes}=swarm_read_routes:accept(undefined,Key,Now,B,Id),
        Check=fun(State) ->
            [?assertEqual({error,no_read_route},
                swarm_gossip_send:send_answer(A,C,Topic,Packet,S#{id := Local,read_routes => State}))
                || Local <- [B,C]]
        end,
        Check(Routes),
        Timeout=receive {timeout,Ref,expire_read_routes}=Msg -> Msg after 1000 -> error(no_cleanup) end,
        {noreply,#{read_routes := Idle}}=info(Timeout,S#{read_routes := Routes}),
        ?assertEqual(undefined,Idle),
        Check(Idle),
        ?assertEqual([],pushed()),
        ?assertEqual(none,sent())
    end).

compact_missing_block_test() -> capabilities_read(missing_block).
compact_legacy_test() -> capabilities_read(legacy).

check_route(#{read_routes := T,records := Records},Key,Via) ->
    ?assertNot(maps:is_key(Key,Records)),
    ?assertEqual({ok,Via},swarm_read_routes:lookup(T,Key,now_ms())).

capabilities_read(LinkState) ->
    {A,AK}=device(),{B,BK}=device(),{C,CK}=device(),
    with_state([A,B,C],fun(S,{Session,InvKey,Ctx}) ->
        Endpoint=fun(Id,Key) ->
            Context=Ctx#{join => swarm_authentication:join(Session,Id,InvKey)},
            S#{id := Id,private := Key,context := Context,peers := [B]}
        end,
        Base=#{<<"instance">> => swarm_hex:random(16),<<"revision">> => 1,<<"device_name">> => <<"Studio">>},
        Caps=case LinkState of
            missing_block ->
                Row=#{<<"state">> => <<"error">>,<<"consent">> => false,<<"available">> => false,
                      <<"error">> => binary:copy(<<"x">>,180)},
                Base#{<<"audio">> => maps:from_keys([<<"speaker">>,<<"microphone">>,<<"broadcast">>],Row)};
            _ -> Base
        end,
        Provider=spawn(fun Serve() ->
            receive {'$gen_call',From,capabilities} -> gen_server:reply(From,Caps),Serve() end
        end),
        true=register(ba_session_device_handler,Provider),
        true=register(swarm_gossip,self()),
        {ok,Reads}=swarm_reads:start_link(),
        try
            %% A only has B. Restore the C link for B's forwarding decision.
            [Link]=ets:take(swarm_direct_path,C),
            {ok,Facts}=swarm_device_facts:init([]),
            {reply,#{},Pending}=swarm_device_facts:handle_call({get,[C]},undefined,Facts),
            Request=receive {'$gen_cast',{make,C,_,_}=Q} -> Q after 1000 -> error(no_read) end,
            %% Older senders used different topic and payload IDs.
            WireRequest=case LinkState of
                legacy -> setelement(3,Request,<<"request:",(swarm_hex:random(16))/binary>>);
                _ -> Request
            end,
            Reader=cast(WireRequest,Endpoint(A,AK)),
            RouteKey={A,C,element(3,WireRequest)},
            ?assertMatch(#{records := #{RouteKey := #{packet := _}},read_routes := undefined},Reader),
            true=ets:insert(swarm_direct_path,Link),
            Relay=hop(A,B,(Endpoint(B,BK))#{peers := [A,C]}),
            [ReturnLink]=ets:take(swarm_direct_path,A),
            Target=hop(B,C,Endpoint(C,CK)),
            case LinkState of
                legacy ->
                    Alias={A,C,element(3,Request)},
                    [legacy=swarm_read_routes:lookup(maps:get(read_routes,State),Alias,now_ms())
                     || State <- [Relay,Target]];
                _ ->
                    check_route(Relay,RouteKey,A),
                    check_route(Target,RouteKey,B)
            end,
            Answer=answer_block(A),
            case LinkState of
                connected ->
                    _=cast(Answer,Target),
                    true=ets:insert(swarm_direct_path,ReturnLink),
                    _=hop(C,B,Relay),
                    _=hop(B,A,Reader);
                legacy ->
                    %% The unrelated ID misses the route. C can now reach A directly.
                    true=ets:insert(swarm_direct_path,ReturnLink),
                    _=cast(Answer,Target),
                    _=hop(C,A,Reader);
                missing_block ->
                    %% Deliver block zero. Hold the final B-to-A datagram until
                    %% after retry, then verify it cannot complete the new read.
                    Last=answer_block(A),
                    Sent=cast(Last,cast(Answer,Target)),
                    true=ets:insert(swarm_direct_path,ReturnLink),
                    B1=hop(C,B,Relay),
                    A1=hop(B,A,Reader),
                    B2=hop(C,B,B1),
                    Late=receive {udp,A,W} -> W after 1000 -> error(no_last_block) end,
                    swarm_network_events:greet(C),
                    assert_blocks(Reads,element(3,Request),[0]),
                    Retry=retry_request(C,Request),
                    {noreply,A2}=info({datagram,B,Late},A1),
                    assert_blocks(Reads,element(3,Retry),[]),
                    [Link]=ets:take(swarm_direct_path,C),
                    Waiting=cast(Retry,A2),
                    true=ets:insert(swarm_direct_path,Link),
                    B3=hop(A,B,B2),
                    [ReturnLink]=ets:take(swarm_direct_path,A),
                    C2=hop(B,C,Sent),
                    _=cast(answer_block(A),C2),
                    _=cast(answer_block(A),C2),
                    true=ets:insert(swarm_direct_path,ReturnLink),
                    B4=hop(C,B,B3),
                    A3=hop(B,A,Waiting),
                    _=hop(C,B,B4),
                    _=hop(B,A,A3);
                disconnected ->
                    %% C loses B before sending. A and C gain a direct path
                    %% before the real reads timer asks again.
                    true=ets:delete(swarm_direct_path,B),
                    true=ets:delete(swarm_direct_path,{neighbour,B}),
                    Sent=cast(Answer,Target),
                    true=ets:insert(swarm_direct_path,ReturnLink),
                    #{waiting := Before}=sys:get_state(Reads),
                    [#{deadline := Deadline,retry_at := At}]=maps:values(Before),
                    swarm_network_events:greet(A),
                    swarm_network_events:greet(C),
                    swarm_network_events:greet(C),
                    Early=retry_request(C,Request,1000),
                    assert_blocks(Reads,element(3,Early),[]),
                    #{waiting := After}=sys:get_state(Reads),
                    [#{deadline := Deadline,retry_at := At}]=maps:values(After),
                    %% Drop the immediate attempt. The original timer must still fire.
                    Retry=retry_request(C,Early),
                    ?assert(erlang:monotonic_time(millisecond)>=At),
                    Waiting=cast(Retry,Reader#{peers := [C]}),
                    Reached=hop(A,C,Sent#{peers := [A]}),
                    Reply=answer_block(A),
                    _=cast(Reply,Reached),
                    _=hop(C,A,Waiting)
            end,
            Event=receive {swarm,_,{reply,_,Caps}}=E -> E after 1000 -> error(no_reply) end,
            {noreply,Ready}=swarm_device_facts:handle_info(Event,Pending),
            ?assertMatch(#{facts := #{C := #{<<"name">> := <<"Studio">>}}},Ready),
            ?assertEqual(none,sent())
        after
            gen_server:stop(Reads),unregister(swarm_gossip),exit(Provider,kill)
        end
    end).

answer_block(A) ->
    receive {'$gen_cast',{direct,A,_,_}=R} -> R after 1000 -> error(no_answer) end.

retry_request(C,Request) -> retry_request(C,Request,3500).
retry_request(C,Request,Timeout) ->
    Retry=receive {'$gen_cast',{make,C,_,_}=Q} -> Q after Timeout -> error(no_retry) end,
    ?assertNotEqual(element(3,Request),element(3,Retry)),Retry.

assert_blocks(Reads,<<"request:",Id/binary>>,Expected) ->
    #{waiting := #{Id := #{blocks := Blocks}}}=sys:get_state(Reads),
    ?assertEqual(Expected,maps:keys(Blocks)).

hop(From,To,S) ->
    receive {udp,To,Wire} ->
        {noreply,Next}=info({datagram,From,Wire},S),Next
    after 1000 -> error({missing_hop,From,To}) end.

busy_neighbour_test() ->
    with_state(fun(S,_) ->
        true=register(swarm_gossip,self()),
        try
            Now=erlang:monotonic_time(millisecond),
            Busy=swarm_load:sample(Now-600,S),
            ?assert(swarm_load:busy()),
            State=(swarm_neighbour_policy:initial(4))#{active := #{<<"B">> => true}},
            [begin
                ?assertEqual(State,swarm_neighbours:neighbour(P,join,request,State)),
                receive {'$gen_cast',{neighbour,P,join,D}} -> ok after 100 -> error(no_reply) end
            end || {P,D} <- [{<<"C">>,full},{<<"B">>,accepted}]],
            _=lists:foldl(fun(_,Acc) -> swarm_load:sample(erlang:monotonic_time(millisecond),Acc) end,
                          Busy,lists:seq(1,5)),
            ?assertNot(swarm_load:busy()),
            ets:update_element(swarm_gossip,load,{2,Now-600}),
            ?assert(swarm_load:busy())
        after unregister(swarm_gossip) end
    end).

inspect_relay_remembers_first_hop_test() ->
    {Reader,RK}=device(),{Target,TK}=device(),{Prev,_}=device(),{Next,_}=device(),
    with_state([Prev,Next],fun(S,{Session,InvKey,Ctx}) ->
        Id=binary:copy(<<"A">>,32),
        Relay=fun(From,Key,To,Topic,Value) ->
            C=Ctx#{join => swarm_authentication:join(Session,From,InvKey)},
            Packet=swarm_gossip_record:sign(C,From,Key,{To,Topic,Value},now_ms()),
            seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},
                   <<"message">> => swarm_gossip_send:control(Packet)})
        end,
        Read=Relay(Reader,RK,Target,<<"request:",Id/binary>>,
                   #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => true}),
        _=swarm_load:sample(erlang:monotonic_time(millisecond)-600,S),
        {noreply,Skipped}=info({datagram,Prev,Read},S),
        ?assertEqual(undefined,maps:get(read_routes,Skipped)),
        ?assertEqual([],pushed()),
        _=swarm_load:sample(erlang:monotonic_time(millisecond),S),
        {noreply,Seen}=info({datagram,Prev,Read},Skipped),
        ?assertMatch([{[Next],#{<<"kind">> := <<"relay">>}}],pushed()),
        ?assertMatch(#{received := 1},swarm_gossip_heard:trace_stats()),
        ?assertNot(ets:member(swarm_gossip,{Reader,Target,<<"request:",Id/binary>>})),
        %% Evict the first trace from the 512-entry ring. Only the request
        %% store can recognise the duplicate from a different neighbour now.
        [swarm_gossip_heard:trace_received(#{author => Target,subject => Reader,
            topic => <<"answer:",Id/binary,":0">>,revision => N,value => #{}},Seen)
            || N <- lists:seq(1,512)],
        {noreply,Again}=info({datagram,Next,Read},Seen),
        ?assertMatch(#{received := 513},swarm_gossip_heard:trace_stats()),
        check_route(Again,{Reader,Target,<<"request:",Id/binary>>},Prev),
        ?assertEqual([],pushed()),
        _=swarm_load:sample(erlang:monotonic_time(millisecond)-600,Again),
        Answer=Relay(Target,TK,Reader,<<"answer:",Id/binary,":0">>,#{<<"data">> => <<"ok">>,<<"more">> => false}),
        {noreply,_}=info({datagram,Next,Answer},Again),
        ?assertMatch([{[Prev],#{<<"kind">> := <<"relay">>}}],pushed()),
        ?assertEqual(none,sent())
    end).

%% A Device that has had a river record of the target knows the next hop: a
%% routed read takes only that one, and a relayed (fallback) read still branches.
reads_follow_the_way_the_targets_records_came_test() ->
    {Reader,RK}=device(),{Target,TK}=device(),{Prev,_}=device(),{Next,_}=device(),{Other,_}=device(),
    with_state([Prev,Next,Other],fun(S,{Session,InvKey,Ctx}) ->
        Sign=fun(From,Key,Subject,Topic,Value) ->
            C=Ctx#{join => swarm_authentication:join(Session,From,InvKey)},
            swarm_gossip_record:sign(C,From,Key,{Subject,Topic,Value},now_ms())
        end,
        Read=fun(Kind,Id) ->
            Packet=Sign(Reader,RK,Target,<<"request:",Id/binary>>,
                #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => true}),
            seal(#{<<"kind">> => Kind,<<"to">> => {bytes,binary:decode_hex(Target)},
                   <<"message">> => swarm_gossip_send:control(Packet)})
        end,
        Heard=river(Next,Sign(Target,TK,Session,<<"session_name">>,#{<<"name">> => <<"Far">>}),S),
        _=pushed(),
        {noreply,S1}=info({datagram,Prev,Read(<<"route">>,binary:copy(<<"A">>,32))},Heard),
        ?assertMatch([{[Next],#{<<"kind">> := <<"route">>}}],pushed()),
        {noreply,S2}=info({datagram,Prev,Read(<<"relay">>,binary:copy(<<"B">>,32))},S1),
        ?assertEqual(lists:sort([Next,Other]),lists:sort([P || {[P],#{<<"kind">> := <<"relay">>}} <- pushed()])),
        %% Its own read takes the hop too, until it gives up on it.
        Own=fun(Id,State) ->
            _=cast({make,Target,<<"request:",Id/binary>>,
                #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => false}},State),
            [{P,Kind} || {[P],#{<<"kind">> := Kind}} <- pushed()]
        end,
        ?assertEqual([{Next,<<"route">>}],Own(binary:copy(<<"C">>,32),S2)),
        swarm_gossip_heard:learn_way(Target,Other),
        swarm_neighbour_health:observe(Other,timeout),
        swarm_neighbour_health:observe(Other,timeout),
        ?assertEqual([{Next,<<"route">>}],Own(binary:copy(<<"F">>,32),S2)),
        swarm_neighbour_health:observe(Other,10),
        ?assertEqual([{Other,<<"route">>}],Own(binary:copy(<<"1">>,32),S2)),
        %% The second try turns to another neighbour instead of flooding.
        swarm_gossip_heard:learn_way(Target,Next),
        Turned=cast({reroute,Target},S2),
        ?assertMatch([{P,<<"route">>}] when P=/=Next,Own(binary:copy(<<"D">>,32),Turned)),
        %% Only a Device that knows no way floods.
        swarm_gossip_heard:forget_way(Target),
        Lost=cast({reroute,Target},Turned),
        ?assertEqual(lists:sort([{Prev,<<"relay">>},{Next,<<"relay">>},{Other,<<"relay">>}]),
                     lists:sort(Own(binary:copy(<<"2">>,32),Lost))),
        ?assertMatch(#{<<"no_route">> := [_,0]},maps:get(<<"relay">>,swarm_gossip_heard:kind_stats())),
        %% A stranded relay tries one healthy neighbour without teaching
        %% itself a guessed route. A loop stops on the same request ID.
        swarm_neighbour_health:observe(Other,timeout),
        swarm_neighbour_health:observe(Other,timeout),
        Stranded=Read(<<"route">>,binary:copy(<<"3">>,32)),
        {noreply,Detour}=info({datagram,Prev,Stranded},Lost),
        ?assertMatch([{[Next],#{<<"kind">> := <<"route">>}}],pushed()),
        ?assertEqual(none,swarm_gossip_heard:way(Target)),
        {noreply,_}=info({datagram,Other,Stranded},Detour),
        ?assertEqual([],pushed()),
        %% The collector can read a distant respondent through the neighbour
        %% that just delivered its graph, without flooding the first read.
        Report=Sign(Target,TK,maps:get(id,S),<<"collect_answer:",(binary:copy(<<"4">>,32))/binary>>,
            #{<<"name">> => <<"Far">>,<<"expires_ms">> => now_ms()+10000}),
        {noreply,Collected}=info({datagram,Next,seal(swarm_gossip_send:control(Report))},Detour),
        ?assertEqual([{Next,<<"route">>}],Own(binary:copy(<<"5">>,32),Collected)),
        %% An answer teaches the way again, though Target published nothing new.
        swarm_gossip_heard:forget_way(Target),
        Answer=Sign(Target,TK,Reader,<<"answer:",(binary:copy(<<"B">>,32))/binary,":0">>,#{<<"data">> => <<"ok">>,<<"more">> => false}),
        {noreply,Taught}=info({datagram,Other,seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(Reader)},
            <<"message">> => swarm_gossip_send:control(Answer)})},S2),
        _=pushed(),
        ?assertEqual([{Other,<<"route">>}],Own(binary:copy(<<"E">>,32),Taught))
    end).

addressed_reads_carry_their_subject_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Target=binary:copy(<<"B">>,64),Topic= <<"request:",(binary:copy(<<"C">>,32))/binary>>,
    Read=#{<<"kind">> => <<"read">>,<<"id">> => binary:copy(<<"D">>,32),<<"read">> => <<"capabilities">>,<<"metrics">> => true},
    P=swarm_gossip_record:sign(C,Id,Key,{Target,Topic,Read},now_ms()),
    ?assertMatch({ok,#{author := Id,subject := Target,value := Read}},swarm_gossip_record:check(P,Ctx,now_ms())),
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Id,Topic,Read},now_ms())),
    %% What used to be addressed requests are gossip records now.
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Target,Topic,#{<<"kind">> => <<"ended">>}},now_ms())),
    %% Reads live a minute.
    Old=swarm_gossip_record:sign(C,Id,Key,{Target,Topic,Read},now_ms()-61000),
    ?assertEqual(error,swarm_gossip_record:check(Old,Ctx,now_ms())).

%% A ban stands against a Device's permanent ID. Every Device hears of it and
%% refuses the banned Device's records until a newer record lifts it (Unban).
bans_refuse_the_banned_devices_records_until_lifted_test() ->
    with_session(fun(S,{Session,InvKey,Ctx}) ->
        {Admin,AKey,AC}=signer(Session,InvKey,Ctx),
        {Bad,BKey,BC}=signer(Session,InvKey,Ctx),
        Held=fun(Rev) -> swarm_gossip_record:sign(BC,Bad,BKey,{Bad,<<"privileges">>,#{<<"held">> => []}},Rev) end,
        Ban=fun(Banned,Rev) -> swarm_gossip_record:sign(AC,Admin,AKey,{Bad,<<"ban">>,#{<<"banned">> => Banned}},Rev) end,
        T0=now_ms(),
        S1=river(<<"B">>,Held(T0),S),
        ?assert(maps:is_key({Bad,Bad,<<"privileges">>},maps:get(records,S1))),
        ?assertEqual(gossip_changed,session_event()),
        S2=river(<<"B">>,Ban(true,T0+1),S1),
        ?assertEqual({ban_changed,Bad},session_event()),
        ?assert(swarm_gossip:banned(Bad)),?assertEqual([Bad],swarm_gossip:banned()),
        Rejected=maps:get(rejected,S2),
        S3=river(<<"B">>,Held(T0+2),S2),
        ?assertEqual(Rejected+1,maps:get(rejected,S3)),
        ?assertMatch(#{revision := T0},maps:get({Bad,Bad,<<"privileges">>},maps:get(records,S3))),
        S4=river(<<"B">>,Ban(false,T0+3),S3),
        ?assertEqual({ban_changed,Bad},session_event()),
        ?assertNot(swarm_gossip:banned(Bad)),?assertEqual([],swarm_gossip:banned()),
        S5=river(<<"B">>,Held(T0+4),S4),
        ?assertMatch(#{revision := R} when R=:=T0+4,maps:get({Bad,Bad,<<"privileges">>},maps:get(records,S5)))
    end).

%% A ban is about another Device and lasts for the Session.
ban_records_are_about_another_device_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),{Other,_}=device(),
    P=swarm_gossip_record:sign(C,Id,Key,{Other,<<"ban">>,#{<<"banned">> => true}},now_ms()-86400000),
    ?assertMatch({ok,#{subject := Other,value := #{<<"banned">> := true}}},swarm_gossip_record:check(P,Ctx,now_ms())),
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Id,<<"ban">>,#{<<"banned">> => true}},now_ms())),
    ?assertError(_,swarm_gossip_record:sign(C,Id,Key,{Other,<<"ban">>,#{<<"banned">> => yes}},now_ms())).

%% A wish is news each time, even with the same value: asking again after a
%% decline is signed and sent again. A state promise with the same value is not.
wishes_are_news_test() ->
    with_state(fun(S,_) ->
        S1=cast({make,self,<<"wish:on_air">>,#{}},S),
        ?assertMatch([_,_],pushed()),
        S2=cast({make,self,<<"wish:on_air">>,#{}},S1),
        ?assertMatch([_,_],pushed()),
        S3=cast({make,self,<<"playback">>,facts(<<"Phone">>)},S2),
        ?assertMatch([_,_],pushed()),
        _=cast({make,self,<<"playback">>,facts(<<"Phone">>)},S3),
        ?assertEqual([],pushed())
    end).

%% Everyone keeps a grant holder's answer about X; only X acts on it.
an_answer_is_kept_by_everyone_and_followed_by_its_subject_test() ->
    with_session(fun(S,{Session,InvKey,Ctx}) ->
        #{id := Id}=S,
        {Holder,HKey,HC}=signer(Session,InvKey,Ctx),
        Other=binary:copy(<<"E">>,64),
        Answer=fun(To) -> swarm_gossip_record:sign(HC,Holder,HKey,{To,<<"privilege:on_air">>,#{<<"held">> => true}},now_ms()) end,
        S1=river(<<"B">>,Answer(Other),S),
        ?assertMatch([_],pushed()),
        ?assertEqual(none,session_event()),
        _=river(<<"B">>,Answer(Id),S1),
        ?assertEqual({answered,<<"on_air">>},session_event()),
        %% A wish reaches every Device; the grant holder's process decides.
        {Asker,AKey,AC}=signer(Session,InvKey,Ctx),
        _=river(<<"B">>,swarm_gossip_record:sign(AC,Asker,AKey,{Asker,<<"wish:on_air">>,#{}},now_ms()),S1),
        ?assertMatch({privilege_wish,<<"B">>,Asker,<<"on_air">>,_},session_event())
    end).

%% The Session lane starts again: it is offered the wishes still open, told what
%% is said about this Device, and nothing about others.
a_new_session_lane_gets_open_wishes_and_its_own_rulings_test() ->
    with_session(fun(#{id := Id}=S,{Session,InvKey,Ctx}) ->
        {Asker,AKey,AC}=signer(Session,InvKey,Ctx),
        {Holder,HKey,HC}=signer(Session,InvKey,Ctx),
        T0=now_ms(),
        Ruling=fun(To,Value) -> swarm_gossip_record:sign(HC,Holder,HKey,{To,<<"privilege:on_air">>,Value},T0+3) end,
        S1=river(<<"B">>,swarm_gossip_record:sign(AC,Asker,AKey,{Asker,<<"wish:on_air">>,#{}},T0),S),
        S2=river(<<"B">>,Ruling(Id,#{<<"held">> => true}),S1),
        ?assertMatch({privilege_wish,<<"B">>,Asker,<<"on_air">>,T0},session_event()),
        ?assertEqual({answered,<<"on_air">>},session_event()),
        S2=cast({replay_lane,swarm_session_lane},S2),
        ?assertEqual([{answered,<<"on_air">>},{privilege_wish,undefined,Asker,<<"on_air">>,T0}],
            lists:sort([session_event(),session_event()])),
        ?assertEqual(none,session_event()),
        S3=river(<<"B">>,Ruling(Asker,#{<<"held">> => false,<<"wish_revision">> => T0}),S2),
        S3=cast({replay_lane,swarm_session_lane},S3),
        ?assertEqual({answered,<<"on_air">>},session_event()),
        ?assertEqual(none,session_event()),
        flush()
    end).

%% A wish is open until the Device holds the privilege or a grant holder
%% answers it; asking again opens it again.
a_wish_is_open_until_answered_test() ->
    with_session(fun(S,{Session,InvKey,Ctx}) ->
        Me=S#{state => authorized,held => []},
        {Asker,AKey,AC}=signer(Session,InvKey,Ctx),
        {Holder,HKey,HC}=signer(Session,InvKey,Ctx),
        T0=now_ms(),
        Wish=fun(Rev) -> swarm_gossip_record:sign(AC,Asker,AKey,{Asker,<<"wish:on_air">>,#{}},Rev) end,
        Answer=swarm_gossip_record:sign(HC,Holder,HKey,
            {Asker,<<"privilege:on_air">>,#{<<"held">> => false,<<"wish_revision">> => T0}},T0+3),
        S1=river(<<"B">>,Wish(T0),S),
        ?assertEqual(#{Asker => [<<"on_air">>]},swarm_privileges:open_requests(Me)),
        ?assertEqual({privilege_wish,<<"B">>,Asker,<<"on_air">>,T0},session_event()),
        ?assertEqual(none,udp()),
        ?assertEqual(S1,cast({pass_on,<<"B">>,Asker,<<"wish:on_air">>,T0},S1)),
        ?assertMatch([_],pushed()),
        S2=river(<<"B">>,Answer,S1),
        ?assertEqual(#{},swarm_privileges:open_requests(Me)),
        ?assertMatch([_],pushed()),
        ?assertEqual(S2,cast({pass_on,<<"B">>,Asker,<<"wish:on_air">>,T0},S2)),
        ?assertEqual(none,udp()),
        {noreply,Greeting}=info({path_connected,<<"C">>},S2),
        ?assertMatch([{[<<"C">>],#{<<"kind">> := <<"digest">>}}],pushed()),
        {noreply,Greeted}=info({greet,<<"C">>},Greeting),
        ?assertEqual(maps:get(records,S2),maps:get(records,Greeted)),
        ?assertEqual([{[<<"C">>],#{<<"kind">> => <<"river">>,<<"record">> => Answer}}],pushed()),
        S3=river(<<"B">>,Wish(T0+2),S2),
        ?assertEqual(#{Asker => [<<"on_air">>]},swarm_privileges:open_requests(Me)),
        _=river(<<"B">>,swarm_gossip_record:sign(AC,Asker,AKey,{Asker,<<"privileges">>,#{<<"held">> => [<<"on_air">>]}},T0+3),S3),
        ?assertEqual(#{},swarm_privileges:open_requests(Me)),
        flush()
    end).

%% A peer misses two changes while disconnected. A new path should replay
%% only the latest signed revision, even if an old packet arrives afterwards.
repair_wire(Kind) ->
    receive {udp,<<"B">>,Wire} ->
        #{<<"kind">> := Kind}=open(Wire),
        ?assert(byte_size(Wire)=<1200),
        Wire
    after 500 -> error({missing,Kind}) end.

deliver_wire(Wire,S) ->
    {noreply,Next}=info({datagram,<<"B">>,Wire},S),Next.
%% Every datagram for B, until none arrives for a moment (they are delivered asynchronously).
repair_wires() -> receive {udp,<<"B">>,Wire} -> [Wire|repair_wires()] after 30 -> [] end.

%% Advance the real per-peer retry without sleeping through the backoff.
fire_retry(#{repair_peers := #{<<"B">> := #{retry_timer := Ref}}}=S) ->
    erlang:cancel_timer(Ref),
    info({timeout,Ref,{state_resync,<<"B">>}},S).

periodic_repair_skips_pending_retry_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Pending=swarm_gossip_river:probe(<<"B">>,Origin),
        repair_wire(<<"digest">>),
        {noreply,Skipped}=info(repair,Pending),
        ?assertEqual([],repair_wires()),
        {noreply,Retried}=fire_retry(Skipped),
        Match=deliver_wire(repair_wire(<<"digest">>),Retried),
        {noreply,Next}=info(repair,Match),
        repair_wire(<<"digest">>),
        swarm_gossip_river:forget(<<"B">>,Next)
    end).

%% More than one offer fits. Lose every other digest on the open path.
multi_page_repair_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        rand:seed(exsss,{17,18,19}),
        Sender=lists:foldl(fun(I,S) ->
            Id=binary:encode_hex(<<I:128>>),
            Next=cast({make,session,<<"chat:",Id/binary>>,#{<<"text">> => Id}},S),
            repair_wire(<<"river">>),Next
        end,Origin,lists:seq(1,70)),
        {Micros,_}=timer:tc(fun() ->
            lists:foreach(fun(_) ->
                {noreply,_}=info(repair,Sender),
                repair_wire(<<"digest">>)
            end,lists:seq(1,100))
        end),
        io:format(user,"70-record digest including sealed test handoff ~p us/check~n",[Micros/100]),
        Receiver=Origin#{id := <<"receiver">>},
        Fixed=lists:foldl(fun
            (_,#{records := R}=S) when map_size(R)=:=70 -> S;
            (I,S) ->
                {noreply,Next}=case I of 1 -> info(repair,S);_ -> fire_retry(S) end,
                Digest=repair_wire(<<"digest">>),
                case I rem 2 of
                    1 -> Next;
                    0 ->
                        deliver_wire(Digest,Sender),
                        %% 70 records are offered in two pages.
                        [First|_]=Offers=repair_wires(),
                        #{<<"record">> := Ids}=open(First),
                        ?assertEqual(1024,byte_size(Ids)),
                        Asked=lists:foldl(fun deliver_wire/2,Next,Offers),
                        %% All of it is asked for, eight to a frame; this test fetches one frame a round.
                        case repair_wires() of
                            [] -> Asked;
                            [Want|_] ->
                                #{<<"kind">> := <<"want">>,<<"record">> := Wanted}=open(Want),
                                ?assert(byte_size(Wanted)=<128),
                                deliver_wire(Want,Sender),
                                lists:foldl(fun(_,Acc) -> deliver_wire(repair_wire(<<"river">>),Acc) end,
                                            Asked,lists:seq(1,byte_size(Wanted) div 16))
                        end
                end
        end,Receiver,lists:seq(1,50)),
        ?assertEqual(maps:get(records,Sender),maps:get(records,Fixed))
    end).

%% A new path costs a digest. Only a neighbour that sends none (an older one) gets everything.
a_new_path_sends_a_digest_and_only_a_silent_neighbour_gets_the_greeting_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        S=cast({make,session,<<"response_setting">>,#{<<"response_ms">> => 350,<<"automatic">> => false}},Origin),
        repair_wires(),
        {noreply,Greeting}=info({path_connected,<<"B">>},S),
        Digest=repair_wire(<<"digest">>),
        ?assertEqual([],repair_wires()),
        {noreply,_}=info({greet,<<"B">>},Greeting),
        ?assertMatch([_],[W || W <- repair_wires(),#{<<"kind">> := <<"river">>} <- [open(W)]]),
        %% Its digest arrived first: nothing follows, and equal digests offer nothing.
        Heard=deliver_wire(Digest,Greeting),
        {noreply,_}=info({greet,<<"B">>},Heard),
        ?assertEqual([],repair_wires())
    end).

%% Everything a neighbour offers that is missing is asked for, eight to a frame, and compared again.
an_offer_is_asked_for_in_full_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Ids= <<<<I:128>> || I <- lists:seq(1,20)>>,
        Asked=input(udp,<<"B">>,<<"offer">>,Ids,Origin),
        Wants=[byte_size(maps:get(<<"record">>,open(W))) || W <- repair_wires()],
        ?assertEqual([128,128,64],Wants),
        {noreply,_}=info({resync,<<"B">>},Asked),
        repair_wire(<<"digest">>)
    end).

open_link_repairs_missed_setting_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Change=fun(Ms,S) ->
            cast({make,session,<<"response_setting">>,#{<<"response_ms">> => Ms,<<"automatic">> => false}},S)
        end,
        First=Change(350,Origin),
        Receiver=deliver_wire(repair_wire(<<"river">>),Origin#{id := <<"receiver">>}),
        Latest=Change(400,First),
        Lost=repair_wire(<<"river">>),
        %% Drop the first offer too. Recover on the scheduled retry.
        {noreply,R1}=info(repair,Receiver),
        deliver_wire(repair_wire(<<"digest">>),Latest),
        repair_wire(<<"offer">>),
        {noreply,R2}=fire_retry(R1),
        Digest=repair_wire(<<"digest">>),
        deliver_wire(Digest,Latest),
        Offer=repair_wire(<<"offer">>),
        deliver_wire(Offer,R2),
        Want=repair_wire(<<"want">>),
        deliver_wire(Want,Latest),
        Replay=repair_wire(<<"river">>),
        ?assertEqual(open(Lost),open(Replay)),
        io:format(user,"Repair envelope bytes ~p~n",[[byte_size(W) || W <- [Digest,Offer,Want,Replay]]]),
        Fixed=deliver_wire(Replay,R2),
        ?assertEqual(maps:get(records,Latest),maps:get(records,Fixed)),
        {noreply,_}=fire_retry(Fixed),
        deliver_wire(repair_wire(<<"digest">>),Latest),
        ?assertEqual(none,udp())
    end).

reconnect_repairs_missed_setting_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        #{id := Author,context := #{session := Session}}=Origin,
        Topic= <<"response_setting">>,
        Change=fun(Ms,S) ->
            cast({make,session,Topic,#{<<"response_ms">> => Ms,<<"automatic">> => false}},S)
        end,
        %% A delayed gossip mailbox must sign the revision the session cached.
        Rev=erlang:system_time(millisecond)-50,
        First=cast({make,session,Topic,#{<<"response_ms">> => 350,<<"automatic">> => false},Rev},Origin),
        {<<"B">>,#{<<"record">> := Old}}=udp(),
        Receiver=river(<<"B">>,Old,Origin#{id := <<"receiver">>}),
        ets:delete(swarm_direct_path,{neighbour,<<"B">>}),
        Latest=Change(400,Change(5000,First)),
        ?assertEqual(none,udp()),
        Key={Author,Session,Topic},
        ?assertMatch(#{revision := Rev,value := #{<<"response_ms">> := 350}},maps:get(Key,maps:get(records,Receiver))),
        ets:insert(swarm_direct_path,{{neighbour,<<"B">>},true}),
        {noreply,Greeting}=info({path_connected,<<"B">>},Latest),
        [{_,#{<<"kind">> := <<"digest">>}}]=pushed(),
        {noreply,_}=info({greet,<<"B">>},Greeting),
        [{_,#{<<"kind">> := <<"river">>,<<"record">> := New}}]=pushed(),
        Repaired=river(<<"B">>,Old,river(<<"B">>,New,Receiver)),
        ?assertEqual(maps:get(Key,maps:get(records,Latest)),maps:get(Key,maps:get(records,Repaired)))
    end).

%% One publication, many independent gossip states in one VM. Real signing,
%% verification, duplicate suppression and forwarding. Four fake ICE agents
%% connect a ring with two shortcuts per node, without sockets or media.
gossip_scale_test_() ->
    {timeout,120,fun() ->
        N=list_to_integer(os:getenv("BA_GOSSIP_NODES","1000")),
        true=N>6,
        W=ba_audio_trace:summary(15000,[],#{},0),
        Id=binary:copy(<<"1">>,32),
        Chat=#{<<"level">> => <<"trace">>,<<"text">> => swarm_trace:text(W),<<"trace">> => W},
        ?assertEqual({4,4},simulate(N,{make,self,<<"here">>,false})),
        Message={make,session,<<"chat:",Id/binary>>,Chat},
        Control={make,session,<<"response_setting">>,#{<<"response_ms">> => 350,<<"automatic">> => false}},
        ?assertEqual({N-1,4+3*(N-1)},simulate(N,Control)),
        %% Lose both directions of one edge at the publisher.
        {Reached,Sent}=simulate(N,Message,[1,2]),
        ?assertEqual(N-1,Reached),
        ?assert(Sent=<4+3*(N-1)-2)
    end}.

simulate(N,Message) -> simulate(N,Message,[]).
simulate(N,Message,Cut) ->
    with_state([<<"1">>,<<"2">>,<<"3">>,<<"4">>],fun(Origin,_) ->
        %% Swap the four transport destinations for each simulated sender.
        Agents=[ets:lookup_element(swarm_direct_path,integer_to_binary(I),2) || I <- lists:seq(1,4)],
        Start=maps:get(id,Origin),
        Nodes=list_to_tuple([Start|[integer_to_binary(I) || I <- lists:seq(2,N)]]),
        Step=trunc(math:sqrt(N)),
        Links=fun(I) ->
            Ns=[1+((I-1+N+D) rem N) || D <- [-1,1,-Step,Step]],
            case lists:member(I,Cut) of true -> Ns--Cut;false -> Ns end
        end,
        Empty=Origin#{private := undefined},
        simulate(queue:in({1,Message},queue:new()),#{},Nodes,Links,Agents,Empty,Origin,0)
    end).

simulate(Q,States,Nodes,Links,Agents,Empty,Origin,Sent) ->
    case queue:out(Q) of
        {empty,_} ->
            %% Advance virtual time only after all immediate handoffs.
            Timers=[{I,{forward,P}} || {I,#{deferred := Pending}} <- maps:to_list(States),
                                       P <- maps:keys(Pending)],
            case Timers of
                [] -> {map_size(States)-1,Sent};
                _ -> simulate(queue:from_list(Timers),States,Nodes,Links,Agents,Empty,Origin,Sent)
            end;
        {{value,{I,Event}},Rest} ->
            Neighbours=Links(I),
            ets:delete_all_objects(swarm_direct_path),
            Peers=[element(J,Nodes) || J <- Neighbours],
            ets:insert(swarm_direct_path,lists:zip(Peers,lists:sublist(Agents,length(Peers)))++
                       [{{neighbour,P},true} || P <- Peers]),
            State=case Event of
                {make,_,_,_} -> cast(Event,Origin);
                _ ->
                    S=maps:get(I,States,Empty#{id := element(I,Nodes)}),
                    {noreply,Next}=info(Event,S),
                    ?assertEqual(0,maps:get(rejected,Next)),Next
            end,
            #{sent := Total}=swarm_gossip_heard:transport_stats(),
            More=lists:foldl(fun(_,Acc) ->
                receive {udp,Port,Wire} ->
                    J=lists:nth(binary_to_integer(Port),Neighbours),
                    queue:in({J,{datagram,element(I,Nodes),Wire}},Acc)
                after 1000 -> error(missing_handoff) end
            end,Rest,lists:seq(1,Total-Sent)),
            simulate(More,States#{I => State},Nodes,Links,Agents,Empty,Origin,Total)
    end.

calibration_failure_record_test() ->
    #{check := Check}=swarm_gossip_record:topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    ?assertEqual(ok,Check(#{<<"failed">> => <<"Analysis timed out.">>})),
    ?assertError(_,Check(#{<<"failed">> => binary:copy(<<"x">>,641)})),
    %% A finished member lists what its microphone heard, one entry per detected path.
    Done=#{<<"detected">> => 2,<<"total">> => 3,<<"clipped">> => 0,<<"arrivals">> => [[1,-21270,68],[3,-16170,58]]},
    ?assertEqual(ok,Check(Done)),
    ?assertError(_,Check(Done#{<<"arrivals">> := [[1,-21270,68]]})),
    ?assertEqual(ok,Check(Done#{<<"arrivals">> := [[1,-21270,68],[4,0,50]]})),  % after a silent slot
    ?assertEqual(ok,Check(Done#{<<"arrivals">> := [[1,-21270,68],[128,0,50]]})),
    ?assertError(_,Check(Done#{<<"arrivals">> := [[1,-21270,68],[129,0,50]]})),
    ?assertError(_,Check(Done#{<<"arrivals">> := [[1,-21270,68],[2,1250000,50]]})),
    %% Several input devices can hear each slot; preserve every detected pair.
    Multi=Done#{<<"detected">> := 32,<<"total">> := 64,<<"arrivals">> := lists:duplicate(32,[1,30000,60])},
    ?assertEqual(ok,Check(Multi)),
    ?assertError(_,Check(Multi#{<<"total">> := 4097})),
    %% An entry: up to 16 outputs, a bit per onboard output.
    Entry=#{<<"ready_ms">> => 1,<<"outputs">> => 4,<<"onboard">> => 2#1100,<<"switch">> => 2,<<"reach_mm">> => 80},
    ?assertEqual(ok,Check(Entry)),
    ?assertEqual(ok,Check(Entry#{<<"outputs">> := 0,<<"onboard">> := 0,<<"switch">> := 0})),
    ?assertError(_,Check(Entry#{<<"onboard">> := 2#10000})),
    ?assertEqual(ok,Check(Entry#{<<"outputs">> := 16,<<"onboard">> := 0,<<"switch">> := 0})),
    ?assertError(_,Check(Entry#{<<"outputs">> := 17,<<"onboard">> := 0,<<"switch">> := 0})),
    ?assertError(_,Check(maps:remove(<<"onboard">>,Entry))),
    ?assertError(_,Check(Entry#{<<"switch">> := 4})),
    ?assertError(_,Check(Entry#{<<"reach_mm">> := 5000})),
    %% A plan: every member may advertise 16 outputs, at most 128 slots in all.
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    ?assertEqual(ok,Check(#{<<"start_ms">> => 1,<<"stack">> => [[A,8,3,0,200],[B,7,0,2,80]]})),
    ?assertEqual(ok,Check(#{<<"start_ms">> => 1,<<"stack">> => [[A,8,3,0,200],[B,8,0,2,80]]})),
    ?assertEqual(ok,Check(#{<<"start_ms">> => 1,<<"stack">> => lists:duplicate(8,[A,16,0,0,200])})),
    ?assertError(_,Check(#{<<"start_ms">> => 1,<<"stack">> => [[B,16,0,2,80]|lists:duplicate(7,[A,16,0,0,200])]})),
    ?assertError(_,Check(#{<<"start_ms">> => 1,<<"stack">> => [[A,2,3,0]]})).

%% A member's readiness and the plan carry a Bluetooth mask, a bit per
%% output; entries without it, from older Devices, still pass.
calibration_bluetooth_mask_test() ->
    #{check := Check}=swarm_gossip_record:topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    Ready=#{<<"ready_ms">> => 1,<<"outputs">> => 4,<<"onboard">> => 2#1100,<<"switch">> => 2,<<"reach_mm">> => 200},
    ?assertEqual(ok,Check(Ready)),
    ?assertEqual(ok,Check(Ready#{<<"bluetooth">> => 2#0011})),
    ?assertError(_,Check(Ready#{<<"bluetooth">> => 2#10000})),
    ?assertError(_,Check(Ready#{<<"other">> => 0})),
    Id=binary:copy(<<"B">>,64),
    ?assertEqual(ok,Check(#{<<"start_ms">> => 1,<<"stack">> => [[Id,4,2#1100,2,200]]})),
    ?assertEqual(ok,Check(#{<<"start_ms">> => 1,<<"stack">> => [[Id,4,2#1100,2,200,2#0011]]})),
    ?assertError(_,Check(#{<<"start_ms">> => 1,<<"stack">> => [[Id,4,2#1100,2,200,16]]})),
    ?assertError(_,Check(#{<<"start_ms">> => 1,<<"stack">> => [[Id,4,2#1100,2,200,0,0]]})).

calibration_reference_summary_fits_one_packet_test() ->
    {Session,InvKey,Ctx}=context(),{Id,Key,C}=signer(Session,InvKey,Ctx),
    Topic= <<"calibrate:",(binary:copy(<<"A">>,32))/binary>>,
    #{check := Check}=swarm_gossip_record:topic(Topic),
    Bin= << <<Slot:8,-1199999:32/signed,200:8>> || Slot <- lists:seq(1,128) >>,
    Value=#{<<"detected">> => 4096,<<"total">> => 4096,<<"clipped">> => 4294967295,<<"arrivals_bin">> => Bin},
    ?assertEqual(ok,Check(Value)),
    Packet=swarm_gossip_record:sign(C,Id,Key,{Id,Topic,Value},now_ms()),
    ?assert(byte_size(Packet)=<1090),
    ?assertError(_,Check(Value#{<<"detected">> := 127})),
    ?assertError(_,Check(Value#{<<"arrivals_bin">> := <<0:8,0:32,0:8>>})).

%% A sealed message opens only with the same Session's key and id.
seal_opens_only_for_its_session_test() ->
    Key=crypto:strong_rand_bytes(32),Payload=#{<<"kind">> => <<"control">>},
    Sealed=swarm_gossip_seal:seal(Key,<<"session-a">>,Payload),
    ?assertEqual(Payload,swarm_gossip_seal:open(Key,<<"session-a">>,Sealed)),
    ?assertError(_,swarm_gossip_seal:open(Key,<<"session-b">>,Sealed)),
    ?assertError(_,swarm_gossip_seal:open(crypto:strong_rand_bytes(32),<<"session-a">>,Sealed)).

spatial_promise_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),
    Value=#{<<"group">> => binary:copy(<<"F">>,32),<<"role">> => binary:copy(<<"a">>,32),
            <<"position">> => [-2.25,1.3,1.85],
            <<"heard">> => << <<Slot:8,-1199999:24/signed,200:8>> || Slot <- lists:seq(1,128) >>},
    Packet=swarm_gossip_record:sign(C,Id,Key,{Id,<<"spatial">>,Value},Now),
    ?assertMatch({ok,#{author := Id,value := Value}},swarm_gossip_record:check(Packet,Ctx,Now)),
    ?assertEqual(group,swarm_gossip_record:delivery(swarm_gossip_record:topic(<<"spatial">>))).

session_setting_overtakes_queued_reporting_test() ->
    with_state(fun(S,_) ->
        Topic= <<"collect_request:",(binary:copy(<<"A">>,32))/binary>>,
        Value=#{<<"kind">> => <<"devices">>,<<"expires_ms">> => now_ms()+10000},
        {noreply,Queued}=swarm_gossip_server:handle_cast({make,session,Topic,Value},S),
        ?assertMatch(#{report_waiting := 1,processed := 0},swarm_gossip_work:stats(Queued)),
        {noreply,Changed}=swarm_gossip_server:handle_cast(
            {make,session,<<"session_name">>,#{<<"name">> => <<"Current">>}},Queued),
        ?assertEqual(#{get(session) => #{<<"name">> => <<"Current">>}},swarm_gossip:values(<<"session_name">>)),
        ?assertMatch(#{report_waiting := 1,processed := 0},swarm_gossip_work:stats(Changed)),
        ?assertMatch(#{report_waiting := 0,processed := 1},swarm_gossip_work:stats(drain(Changed)))
    end).

first_repair_offer_includes_session_settings_despite_chat_history_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        History=lists:foldl(fun(I,S) ->
            Id=binary:encode_hex(<<I:128>>),
            Next=cast({make,session,<<"chat:",Id/binary>>,#{<<"text">> => Id}},S),
            repair_wire(<<"river">>),Next
        end,Origin,lists:seq(1,300)),
        Named=cast({make,session,<<"session_name">>,#{<<"name">> => <<"PCS">>}},History),
        Name=repair_wire(<<"river">>),
        Ready=cast({make,session,<<"response_setting">>,#{<<"response_ms">> => 6500,<<"automatic">> => false}},Named),
        Response=repair_wire(<<"river">>),
        #{<<"record">> := NamePacket}=open(Name),NameFp=swarm_gossip_river:fingerprint(NamePacket),
        Keys=maps:keys(swarm_gossip_river:inventory(Ready)),
        %% Choose a repeatable old random window that excludes the name.
        [Seed|_]=[N || N <- lists:seq(1,100),begin
            rand:seed(exsss,{N,2,3}),Start=rand:uniform(length(Keys)),
            not lists:member(NameFp,lists:sublist(Keys++Keys,Start,256))
        end],
        rand:seed(exsss,{Seed,2,3}),
        _=input(udp,<<"B">>,<<"digest">>,swarm_gossip_river:digest(#{}),Ready),
        [First|_]=repair_wires(),#{<<"record">> := Offered}=open(First),
        FirstIds=[Fp || <<Fp:16/binary>> <= Offered],
        ?assert(lists:member(NameFp,FirstIds)),
        #{<<"record">> := ResponsePacket}=open(Response),
        ?assert(lists:member(swarm_gossip_river:fingerprint(ResponsePacket),FirstIds))
    end).

mismatched_peer_retries_after_a_lost_offer_until_comparison_matches_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Sender=cast({make,session,<<"session_name">>,#{<<"name">> => <<"PCS">>}},Origin),
        Name=repair_wire(<<"river">>),
        Waiting=input(udp,<<"B">>,<<"digest">>,swarm_gossip_river:digest(#{}),Sender),
        repair_wires(), % lose the offer, without resetting the connection
        #{repair_peers := #{<<"B">> := #{retry_timer := Ref,next_retry_ms := Due}}}=Waiting,
        ?assert(Due>=now_ms()),
        Retrying=swarm_gossip_river:resync(<<"B">>,Ref,Waiting),
        repair_wire(<<"digest">>),
        #{repair_peers := #{<<"B">> := #{rounds := 1,retry_timer := Next}}}=Retrying,
        erlang:cancel_timer(Ref),
        ?assert(is_reference(Next)),
        ?assertEqual(Retrying,swarm_gossip_river:resync(<<"B">>,Ref,Retrying)),
        Fixed=input(udp,<<"B">>,<<"digest">>,swarm_gossip_river:digest(swarm_gossip_river:inventory(Sender)),Retrying),
        ?assertEqual(false,erlang:read_timer(Next)),
        ?assertMatch(#{<<"peers">> := [#{<<"status">> := <<"matching">>,<<"last_match_ms">> := _}]},
                     swarm_gossip_river:synchronization(Fixed)),
        %% The missing Device can apply the signed setting when a later replay arrives.
        Learned=deliver_wire(Name,Origin#{id := <<"receiver">>}),
        ?assertEqual(maps:get(records,Sender),maps:get(records,Learned))
    end).

repair_history_rotates_instead_of_repeating_a_random_subset_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Sender=lists:foldl(fun(I,S) ->
            Id=binary:encode_hex(<<I:128>>),
            Next=cast({make,session,<<"chat:",Id/binary>>,#{<<"text">> => Id}},S),
            repair_wire(<<"river">>),Next
        end,Origin,lists:seq(1,300)),
        Hash=swarm_gossip_river:digest(#{}),
        R1=input(udp,<<"B">>,<<"digest">>,Hash,Sender),
        A=offer_ids(repair_wires()),
        R2=input(udp,<<"B">>,<<"digest">>,Hash,R1),
        B=offer_ids(repair_wires()),
        ?assertEqual(256,length(A)),?assertEqual(256,length(B)),
        ?assertEqual(300,length(lists:usort(A++B))),
        #{repair_peers := #{<<"B">> := #{retry_timer := Ref}}}=R2,
        Closed=swarm_gossip_river:forget(<<"B">>,R2),
        ?assertEqual(false,erlang:read_timer(Ref)),
        ?assertEqual(#{<<"peers">> => [],<<"omitted">> => 0},swarm_gossip_river:synchronization(Closed))
    end).

%% A Device that only received the Session's name offers it again after a restart.
received_session_setting_is_saved_and_put_back_test() ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-setting-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),
    os:putenv("BA_IDENTITY_SEED",binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(32)))),
    try with_state([<<"B">>],fun(Origin,_) ->
        _=cast({make,session,<<"session_name">>,#{<<"name">> => <<"PCS">>}},Origin),
        Name=repair_wire(<<"river">>),
        {ok,Store}=swarm_gossip_store:start_link(),unlink(Store),
        try
            Joiner=Origin#{id := <<"receiver">>},
            _=swarm_gossip_store:put_back(Joiner),
            Learned=deliver_wire(Name,Joiner),
            ok=swarm_gossip_store:flush(),
            %% Restarted: nothing held but what is on disk.
            Restarted=swarm_gossip_store:put_back(Joiner),
            ?assertEqual(1,map_size(maps:get(records,Learned))),
            ?assertEqual(maps:keys(maps:get(records,Learned)),maps:keys(maps:get(records,Restarted)))
        after gen_server:stop(Store) end
    end)
    after
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        file:del_dir_r(Dir)
    end.

offer_ids(Wires) ->
    lists:append([[Fp || <<Fp:16/binary>> <= Data] || W <- Wires,
        #{<<"kind">> := <<"offer">>,<<"record">> := Data} <- [open(W)]]).

partial_neighbour_learns_name_later_without_rejoining_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Partial=Origin#{id := <<"receiver">>},
        Agreed=input(udp,<<"B">>,<<"digest">>,swarm_gossip_river:digest(#{}),Partial),
        ?assertMatch(#{<<"peers">> := [#{<<"status">> := <<"matching">>}]},swarm_gossip_river:synchronization(Agreed)),
        %% The peer acquires state later; lose its first live publication.
        Learned=cast({make,session,<<"session_name">>,#{<<"name">> => <<"PCS">>}},Origin),
        repair_wire(<<"river">>),
        {noreply,Checked}=info(repair,Agreed),
        Source=deliver_wire(repair_wire(<<"digest">>),Learned),
        [Offer]=repair_wires(),
        Asked=deliver_wire(Offer,Checked),
        [Want]=repair_wires(),
        Served=deliver_wire(Want,Source),
        [Replay]=repair_wires(),
        Fixed=deliver_wire(Replay,Asked),
        ?assertEqual(maps:get(records,Learned),maps:get(records,Fixed)),
        %% Comparison, not receipt of an arbitrary page, ends recovery.
        {noreply,AfterCheck}=fire_retry(Fixed),
        Matched=deliver_wire(repair_wire(<<"digest">>),Served),
        ?assertMatch(#{<<"peers">> := [#{<<"status">> := <<"matching">>}]},swarm_gossip_river:synchronization(Matched)),
        _=swarm_gossip_river:forget(<<"B">>,AfterCheck),ok
    end).

new_path_does_not_settle_when_first_comparison_is_lost_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        {noreply,Started}=info({path_connected,<<"B">>},Origin),
        repair_wire(<<"digest">>), % lose it
        ?assertMatch(#{<<"peers">> := [#{<<"status">> := <<"comparing">>,<<"next_retry_ms">> := _}]},
                     swarm_gossip_river:synchronization(Started)),
        #{repair_peers := #{<<"B">> := #{retry_timer := Ref}}}=Started,
        Retried=swarm_gossip_river:resync(<<"B">>,Ref,Started),
        erlang:cancel_timer(Ref),repair_wire(<<"digest">>),
        #{repair_peers := #{<<"B">> := #{retry_timer := Next}}}=Retried,
        ?assertEqual(false,maps:is_key(last_compared_ms,maps:get(<<"B">>,maps:get(repair_peers,Retried)))),
        Closed=cast({path_closed,<<"B">>},Retried),
        ?assertEqual(false,erlang:read_timer(Next)),
        ?assertEqual(#{<<"peers">> => [],<<"omitted">> => 0},swarm_gossip_river:synchronization(Closed))
    end).

%% Exercise the real owner mailbox with a signed read near its expiry.
relay_owner_releases_idle_routes_test() ->
    {C,_}=device(),
    with_state([C],fun(S,{Session,InvKey,Ctx}) ->
        Server=proc_lib:spawn(fun() -> gen_server:enter_loop(swarm_gossip_server,[],S) end),
        try
            {A,Key,Context}=signer(Session,InvKey,Ctx),
            Id=swarm_hex:random(16),Topic= <<"request:",Id/binary>>,
            Read=#{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => false},
            #{lifetime := Life}=swarm_gossip_record:topic(Topic),
            Packet=swarm_gossip_record:sign(Context,A,Key,{C,Topic,Read},now_ms()-Life+500),
            Wire=seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(C)},
                        <<"message">> => swarm_gossip_send:control(Packet)}),
            Server!{datagram,A,Wire},
            receive {udp,C,_} -> ok after 1000 -> error(no_forward) end,
            #{read_routes := {Table,Ref},records := Records}=sys:get_state(Server),
            ?assertEqual(Server,ets:info(Table,owner)),
            ?assertNot(maps:is_key({A,C,Topic},Records)),
            receive after erlang:read_timer(Ref)+50 -> ok end,
            ?assertMatch(#{read_routes := undefined},sys:get_state(Server)),
            ?assertEqual(undefined,ets:info(Table))
        after gen_server:stop(Server) end
    end).

live_gossip_timers_retry_and_stop_after_matching_reply_test() ->
    with_state([<<"B">>],fun(Origin,_) ->
        Server=proc_lib:spawn(fun() -> gen_server:enter_loop(swarm_gossip_server,[],Origin) end),
        try
            Server!{path_connected,<<"B">>},
            receive {udp,<<"B">>,_} -> ok after 1000 -> error(no_initial_comparison) end,
            %% Drop the first comparison. The production timer must retry it.
            receive {udp,<<"B">>,Wire} ->
                ?assertMatch(#{<<"kind">> := <<"digest">>},open(Wire))
            after 1500 -> error(no_automatic_retry) end,
            #{repair_peers := #{<<"B">> := #{retry_timer := Ref,rounds := 1}}}=sys:get_state(Server),
            Match=seal(#{<<"kind">> => <<"digest">>,<<"record">> => {bytes,swarm_gossip_river:digest(#{})}}),
            Server!{datagram,<<"B">>,Match},
            Matched=await_matching(Server,erlang:monotonic_time(millisecond)+1000),
            ?assertEqual(false,erlang:read_timer(Ref)),
            ?assertNot(is_map_key(<<"B">>,maps:get(greeting,Matched)))
        after gen_server:stop(Server) end
    end).

await_matching(Server,Deadline) ->
    S=sys:get_state(Server),
    case swarm_gossip_river:synchronization(S) of
        #{<<"peers">> := [#{<<"status">> := <<"matching">>}]} -> S;
        _ ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true -> receive after 10 -> await_matching(Server,Deadline) end;
                false -> error(comparison_not_processed)
            end
    end.

protocols() -> #{<<"/test/player">> => [1,3],<<"/test/sensor">> => [1]}.

protocol_exchange_test() ->
    with_state([<<"wire">>],fun(#{id := A}=S,{Session,InvKey,Ctx}) ->
        {B,Key,C}=signer(Session,InvKey,Ctx),
        Agent=ets:lookup_element(swarm_direct_path,<<"wire">>,2),
        Connect=fun(P) ->
            ets:delete_all_objects(swarm_direct_path),
            ets:insert(swarm_direct_path,[{P,Agent},{{neighbour,P},true}])
        end,
        Old=application:get_env(ba_device,protocols),
        application:set_env(ba_device,protocols,[?MODULE]),
        try
            [begin
                Connect(B),Ref=make_ref(),
                {noreply,Q}=swarm_gossip_server:handle_call({negotiate,<<"/test/player">>,Vs,500},{self(),Ref},S),
                Connect(A),_=hop(A,<<"wire">>,S#{id := B,private := Key,context := C}),
                Connect(B),Done=hop(B,<<"wire">>,Q),
                ?assertEqual(#{},maps:get(negotiations,Done)),
                ?assertMatch(#{status := answered,timeouts := 0},swarm_neighbour_health:get(B)),
                receive {Ref,Answers} -> ?assertEqual(#{B => N},Answers) after 100 -> error(no_reply) end
            end || {Vs,N} <- [{[1,2,3],3},{[2],0}]]
        after
            case Old of
                undefined -> application:unset_env(ba_device,protocols);
                {ok,Modules} -> application:set_env(ba_device,protocols,Modules)
            end
        end
    end).

protocol_timeout_test() ->
    {A,_}=device(),{B,_}=device(),
    with_state([A,B],fun(S,_) ->
        Ref=make_ref(),Name= <<"/test/player">>,
        {noreply,Q}=swarm_gossip_server:handle_call({negotiate,Name,[1],500},{self(),Ref},S),
        [Id]=maps:keys(maps:get(negotiations,Q)),
        Reply=#{<<"id">> => Id,<<"protocol">> => Name,<<"selected">> => 1},
        ?assertEqual(Q,swarm_protocol:received(B,Reply#{<<"selected">> := 2},Q)),
        Next=swarm_protocol:closed(A,Q),
        ?assertEqual(Next,swarm_protocol:received(A,Reply,Next)),
        {noreply,Done}=info({protocol_timeout,Id},Next),
        receive {Ref,Answers} -> ?assertEqual(#{B => unknown},Answers) after 100 -> error(no_reply) end,
        ?assertEqual(Done,swarm_protocol:received(B,Reply,Done)),
        ?assertMatch(#{status := unknown},swarm_neighbour_health:get(A)),
        ?assertMatch(#{status := timeout,timeouts := 1,replies := 0},swarm_neighbour_health:get(B)),
        [swarm_neighbour_health:observe(B,N) || N <- lists:seq(1,8)],
        ?assertMatch(#{status := answered,timeouts := 0,replies := 8,last_reply_ms := 8},
                     swarm_neighbour_health:get(B)),
        swarm_protocol:closed(B,Done),
        ?assertMatch(#{status := unknown},swarm_neighbour_health:get(B)),
        Snapshot=swarm_group:snapshot(swarm:neighbours(swarm:current())),
        ets:delete(swarm_direct_path,A),
        ?assertEqual(lists:sort([A,B]),swarm_group:members(Snapshot))
    end).

%% An application read independent of Device and Audio.
valid_read(#{<<"read">> := <<"temperature">>}) -> ok.
read_lane(_) -> swarm_gossip.
handle_read(#{<<"read">> := <<"temperature">>},_,Request) -> swarm:reply(Request,{ok,4}).
check_reply(_,#{<<"ok">> := N}) when is_integer(N) -> {ok,N}.

indirect_group_test() ->
    {A,AK}=device(),{B,BK}=device(),{C,CK}=device(),
    with_state([A,B,C],fun(S,{Session,InvKey,Ctx}) ->
        Endpoint=fun(Id,Key,Peers) ->
            Context=Ctx#{join => swarm_authentication:join(Session,Id,InvKey)},
            S#{id := Id,private := Key,context := Context,peers := Peers}
        end,
        Origin=Endpoint(A,AK,[B]),Relay=Endpoint(B,BK,[A,C]),Target=Endpoint(C,CK,[B]),
        [Link]=ets:take(swarm_direct_path,C),
        Packet=swarm_gossip_record:sign(maps:get(context,Target),C,CK,
            {Session,<<"session_name">>,#{<<"name">> => <<"Far">>}},now_ms()),
        Heard=river(B,Packet,Origin),
        _=pushed(),
        ?assertEqual([C],swarm_gossip_heard:indirect(16)),
        Old=[{K,application:get_env(ba_device,K)} || K <- [protocols,private_reads]],
        application:set_env(ba_device,protocols,[?MODULE]),
        application:set_env(ba_device,private_reads,?MODULE),
        true=register(swarm_gossip,self()),
        {ok,Reads}=swarm_reads:start_link(),
        try
            Test=self(),
            spawn_link(fun() ->
                Candidates=swarm_group:protocol(swarm:indirect(swarm:current()),<<"/test/sensor">>,[1,2]),
                Frozen=swarm_group:snapshot(swarm_group:resolve(Candidates,1500)),
                Test ! {frozen,Frozen},
                Test ! {result,swarm_group:read(Frozen,#{<<"read">> => <<"temperature">>},1500)}
            end),
            States=group_trip(A,B,C,Link,{Heard,Relay,Target}),
            receive {frozen,Snapshot} ->
                ?assertEqual([C],swarm_group:members(Snapshot)),
                ?assertEqual(1,swarm_group:selection(Snapshot,C))
            after 1000 -> error(no_snapshot) end,
            _=group_trip(A,B,C,Link,States),
            receive {result,Result} -> ?assertEqual(#{C => {ok,4}},Result)
            after 1000 -> error(no_temperature) end,
            ?assertEqual(none,sent())
        after
            gen_server:stop(Reads),unregister(swarm_gossip),
            [case Value of
                undefined -> application:unset_env(ba_device,K);
                {ok,V} -> application:set_env(ba_device,K,V)
            end || {K,Value} <- Old]
        end
    end).

group_trip(A,B,C,Link,{Origin,Relay,Target}) ->
    Request=receive {'$gen_cast',{make,C,_,_}=Q} -> Q after 1000 -> error(no_probe) end,
    Reader=cast(Request,Origin),
    true=ets:insert(swarm_direct_path,Link),
    Via=hop(A,B,Relay),
    [Back]=ets:take(swarm_direct_path,A),
    Reached=hop(B,C,Target),
    Answered=cast(answer_block(A),Reached),
    true=ets:insert(swarm_direct_path,Back),
    Returning=hop(C,B,Via),
    [Link]=ets:take(swarm_direct_path,C),
    {hop(B,A,Reader),Returning,Answered}.

indirect_dead_end_test() ->
    {A,AK}=device(),{B,BK}=device(),{C,_}=device(),{Other,_}=device(),
    with_state([B,Other],fun(S,{Session,InvKey,Ctx}) ->
        Endpoint=fun(Id,K) ->
            S#{id := Id,private := K,context := Ctx#{join => swarm_authentication:join(Session,Id,InvKey)}}
        end,
        swarm_gossip_heard:learn_way(C,B),
        swarm_gossip_heard:learn_way(B,Other),
        true=register(swarm_gossip,self()),
        {ok,Reads}=swarm_reads:start_link(),
        try
            Test=self(),
            spawn_link(fun() ->
                Candidates=swarm_group:protocol(swarm:indirect(swarm:current()),<<"/test/sensor">>,[1]),
                Test ! {partial,swarm_group:snapshot(swarm_group:resolve(Candidates,250))}
            end),
            Request=receive {'$gen_cast',{make,C,_,_}=Q} -> Q after 1000 -> error(no_probe) end,
            _=cast(Request,Endpoint(A,AK)),
            swarm_gossip_heard:forget_way(C),
            _=hop(A,B,Endpoint(B,BK)),
            receive {partial,Snapshot} ->
                ?assertEqual([C],swarm_group:unanswered(Snapshot)),
                ?assertEqual([],swarm_group:members(Snapshot)),
                ?assertEqual(#{},swarm_group:read(Snapshot,#{<<"read">> => <<"temperature">>},250))
            after 1000 -> error(no_partial) end,
            ?assertEqual(none,udp()),
            ?assertEqual(none,sent())
        after gen_server:stop(Reads),unregister(swarm_gossip) end
    end).

spare_sample_wire_test() ->
    with_session(fun(#{id := Id}=S,{Session,InvKey,Ctx}) ->
        {Peer,Key,Context}=signer(Session,InvKey,Ctx),
        Agent=ets:lookup_element(swarm_direct_path,<<"B">>,2),
        true=ets:insert(swarm_direct_path,[{Id,Agent},{{neighbour,Id},true}]),
        Ids=[swarm_hex:random(32) || _ <- lists:seq(1,5)],
        Sender=S#{id := Peer,private := Key,context := Context,peers := [Id]},
        _=cast({spares,Id,Ids},Sender),
        Received=hop(Peer,<<"B">>,S),
        ?assertEqual({spares,Peer,Ids},session_event()),
        ?assertEqual(#{},maps:get(records,Received)),
        ?assertEqual(none,udp()),
        ?assertEqual(none,sent())
    end).

%% A group topic, owned by this module for the test below.
gossip_topic(<<"test_group">>) -> {test_group,group_promise,60000,fun(#{<<"group">> := _}) -> ok end};
gossip_topic(_) -> undefined.
gossip_event(_) -> ok.

group_records_stay_with_members_test() ->
    Lanes=swarm_settings:component(gossip_lanes),
    application:set_env(ba_device,gossip_lanes,
        [case L of {swarm_gossip,W,Owners} -> {swarm_gossip,W,[?MODULE|Owners]};_ -> L end || L <- Lanes]),
    try with_state([<<"B">>,<<"C">>,<<"D">>],fun(S0,{Session,InvKey,Ctx}) ->
        {A,Key,C}=signer(Session,InvKey,Ctx),
        Group=swarm_hex:random(16),Value=#{<<"group">> => Group},
        Packet=swarm_gossip_record:sign(C,A,Key,{A,<<"test_group">>,Value},now_ms()),
        From=fun(Peer,S) -> input(udp,Peer,<<"group">>,Packet,S) end,
        Told=fun() -> lists:sort([To || {[To],#{<<"kind">> := <<"group">>}} <- pushed()]) end,
        %% A Device in no such group keeps and passes on nothing.
        Out=From(<<"B">>,S0),
        ?assertEqual([],Told()),
        ?assertEqual(#{},maps:get(records,Out)),
        In=cast({groups,test,#{Group => [maps:get(id,S0),A,<<"B">>,<<"C">>]}},S0),
        %% Refused from a neighbour outside the group.
        Refused=From(<<"D">>,In),
        ?assertEqual(#{},maps:get(records,Refused)),
        %% Accepted from a member and passed to the other member only, once.
        Got=From(<<"B">>,Refused),
        ?assertEqual([<<"C">>],Told()),
        ?assertEqual(1,map_size(maps:get(records,Got))),
        From(<<"C">>,Got),
        ?assertEqual([],Told()),
        %% This Device's own goes to the members.
        cast({make,self,<<"test_group">>,Value},Got),
        ?assertEqual([<<"B">>,<<"C">>],Told()),
        %% A lost record is repaired: told, asked for and sent.
        Lacking=cast({groups,test,#{Group => [maps:get(id,S0),A,<<"C">>]}},In),
        Holding=cast({groups,test,#{Group => [maps:get(id,S0),A,<<"C">>]}},Got),
        swarm_gossip_group:offer(Holding),
        [{<<"C">>,#{<<"kind">> := <<"group_have">>}=Have}]=[{To,M} || {[To],M} <- pushed()],
        Asked=input(udp,<<"C">>,<<"group_have">>,Have,Lacking),
        [{_,#{<<"kind">> := <<"group_want">>}=Want}]=[{To,M} || {[To],M} <- pushed()],
        input(udp,<<"C">>,<<"group_want">>,Want,Holding),
        [{_,#{<<"kind">> := <<"group">>,<<"record">> := Sent}}]=[{To,M} || {[To],M} <- pushed()],
        ?assertEqual(Packet,Sent),
        ?assertEqual(Lacking,Asked)
    end) after application:set_env(ba_device,gossip_lanes,Lanes) end.
