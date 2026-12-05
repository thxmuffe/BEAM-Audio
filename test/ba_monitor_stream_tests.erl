-module(ba_monitor_stream_tests).
-include_lib("eunit/include/eunit.hrl").

%% Exercise actual addressed blocks and subscription state without sockets,
%% native audio or a periodic request that could disguise idle traffic.
fixture(F) ->
    {ok,PG}=pg:start_link(ba_published_state),
    true=register(ba_gossip,self()),
    _=ba_published_state:open(ba_monitor_state),
    _=ba_published_state:open(ba_membership_state),
    ok=ba_published_state:publish(ba_membership_state,#{status => #{session => session(),state => authorized,members => []}}),
    try F() after
        unregister(ba_gossip),gen_server:stop(PG),
        ets:delete(ba_monitor_state),ets:delete(ba_membership_state),flush()
    end.
flush() -> receive _ -> flush() after 0 -> ok end.
outgoing() -> receive {'$gen_cast',Message} -> [Message|outgoing()] after 0 -> [] end.
session() -> binary:copy(<<"A">>,32).
peer() -> binary:copy(<<"B">>,64).
watch() -> binary:copy(<<"C">>,32).
report() ->
    Row=#{<<"state">> => <<"disabled">>,<<"consent">> => false,<<"available">> => true},
    #{capabilities => #{<<"device_name">> => <<"Test">>,<<"instance">> => binary:copy(<<"D">>,32),
        <<"revision">> => 1,<<"audio">> => maps:from_keys([<<"speaker">>,<<"microphone">>,<<"broadcast">>],Row)},
      levels => #{},snapshot => #{<<"device">> => peer(),<<"session">> => session(),<<"at_us">> => 10,
        <<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],<<"errors">> => []}}.
sender() -> #{watch => undefined,watchers => #{peer() => watch()},sent => #{},reports => #{},revision => 0}.

idle_reports_do_not_send_again_test() -> fixture(fun() ->
    Report=report(),S1=ba_monitor_stream:send_changes(Report,sender()),
    ?assertMatch([{direct,_,_,_}|_],outgoing()),
    Snap=maps:get(snapshot,Report),Caps=maps:get(capabilities,Report),
    Same=Report#{snapshot := Snap#{<<"at_us">> := 999},capabilities := Caps#{<<"revision">> := 88}},
    S2=ba_monitor_stream:send_changes(Same,S1),
    ?assertEqual([],outgoing()),
    Changed=Same#{snapshot := Snap#{<<"neighbours">> := [peer()]}},
    _=ba_monitor_stream:send_changes(Changed,S2),
    ?assertMatch([{direct,_,_,_}|_],outgoing())
end).

packet_counters_do_not_change_topology_test() ->
    R=report(),Snap=maps:get(snapshot,R),
    E=#{<<"native">> => [#{<<"audio_sent">> => 10,<<"audio_send_errors">> => 0}]},
    A=R#{snapshot := Snap#{<<"media">> := [E]}},
    B=R#{snapshot := Snap#{<<"at_us">> := 100,<<"media">> := [E#{<<"native">> := [#{<<"audio_sent">> => 900,<<"audio_send_errors">> => 2}]}]}},
    ?assertEqual(ba_monitor_stream:comparable(A),ba_monitor_stream:comparable(B)),
    ?assertNotEqual(ba_monitor_stream:comparable(A),ba_monitor_stream:comparable(
        B#{snapshot := Snap#{<<"media">> := [E#{<<"held">> => true}]}})).

reports_are_reassembled_and_old_or_unsubscribed_blocks_are_ignored_test() -> fixture(fun() ->
    R=report(),Snap=maps:get(snapshot,R),
    _=ba_monitor_stream:send_changes(R#{snapshot := Snap#{<<"neighbours">> := lists:duplicate(12,peer())}},sender()),
    Messages=outgoing(),
    ?assert(length(Messages)>1),
    Start=#{watch => watch(),reports => #{},blocks => #{}},
    Apply=fun({direct,_,<<"monitor_update:",Watch:32/binary,":",Rest/binary>>,Value},S) ->
        [Revision,N]=binary:split(Rest,<<":">>),
        {noreply,Next}=ba_monitor_stream:handle_cast({block,peer(),Watch,binary_to_integer(Revision),binary_to_integer(N),Value},S),Next
    end,
    Final=lists:foldl(Apply,Start,lists:reverse(Messages)),
    ?assertMatch(#{snapshot := #{<<"device">> := _},levels := #{}},maps:get(peer(),maps:get(reports,Final))),
    ?assertEqual(Final,lists:foldl(Apply,Final,Messages)),
    Gone=Final#{watch := undefined,reports := #{}},
    ?assertEqual(Gone,lists:foldl(Apply,Gone,Messages))
end).

monitor_close_cancels_interest_without_a_remote_poll_test() -> fixture(fun() ->
    S=#{watch => watch(),lease => erlang:monotonic_time(millisecond)-1,reports => #{peer() => #{}},blocks => #{}},
    {noreply,Next}=ba_monitor_stream:handle_info(lease,S),
    ?assertMatch(#{watch := undefined,reports := #{}},Next),
    ?assertEqual([{make,self,<<"monitor_interest">>,#{<<"watch">> => watch(),<<"enabled">> => false}}],outgoing())
end).

new_subscription_gets_a_baseline_and_no_subscribers_get_nothing_test() -> fixture(fun() ->
    S=ba_monitor_stream:send_changes(report(),sender()),_=outgoing(),
    _=ba_monitor_stream:send_changes(report(),S#{watchers := #{peer() => binary:copy(<<"E">>,32)}}),
    ?assertMatch([{direct,_,_,_}|_],outgoing()),
    _=ba_monitor_stream:send_changes(report(),S#{watchers := #{}}),
    ?assertEqual([],outgoing()),
    #{remember := false}=ba_gossip_record:topic(<<"monitor_interest">>),
    #{retain := false}=ba_gossip_record:topic(<<"here">>)
end).

full_block_fits_the_signed_datagram_and_round_trips_test() ->
    {Public,Private}=crypto:generate_key(eddsa,ed25519),Author=binary:encode_hex(Public),
    {Invitation,Key}=ba_authentication:invitation_key(binary:copy(<<"F">>,32)),
    Context=#{session => session(),invitation => Invitation,join => ba_authentication:join(session(),Author,Key)},
    Now=erlang:system_time(millisecond),
    Topic= <<"monitor_update:",(watch())/binary,":1796508740197123:31">>,
    Value=#{<<"data">> => binary:copy(<<"X">>,720),<<"more">> => false},
    Packet=ba_gossip_record:sign(Context,Author,Private,{peer(),Topic,Value},Now),
    ?assert(byte_size(Packet)=<1090),
    ?assertMatch({ok,#{value := Value}},ba_gossip_record:check(Packet,Context,Now)).
