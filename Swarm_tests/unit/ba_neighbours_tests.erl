-module(ba_neighbours_tests).
-include_lib("eunit/include/eunit.hrl").

search_diagnostics_distinguish_backoff_from_connected_test() ->
    S=(fixture(<<"A">>))#{target := 4,retry := make_ref()},
    ?assertEqual(connected,ba_neighbours:discovery_status(S)),
    ?assertMatch(#{phase := backoff,target := 4,accepted := 1},ba_neighbours:search_status(S)),
    Searching=S#{startup := #{join => <<"search">>,tried => [<<"B">>],requested => #{<<"B">> => true}}},
    ?assertMatch(#{phase := searching,contacts_tried := [<<"B">>],requests_pending := [<<"B">>]},
        ba_neighbours:search_status(Searching)).

below_target_search_arms_retry_and_restarts_test() ->
    Join= <<"search">>,
    S=(fixture(<<"A">>))#{target := 4,startup := #{join => Join,tried => [],peers => #{},
        ready => [],requested => #{},until => erlang:monotonic_time(millisecond)-1}},
    {noreply,Waiting}=ba_neighbours:info({search_tick,Join},S),
    ?assertMatch(#{phase := backoff,accepted := 1,target := 4},ba_neighbours:search_status(Waiting)),
    Ref=maps:get(retry,Waiting),?assert(is_reference(Ref)),
    {noreply,Searching}=ba_neighbours:info({search_again,Ref},Waiting),
    ?assertMatch(#{phase := searching},ba_neighbours:search_status(Searching)).

lost_neighbour_starts_repair_without_forgetting_identity_or_rights_test() ->
    Peer=binary:copy(<<"A">>,64),
    S=fixture(Peer),
    {noreply,Next}=ba_neighbours:info({path_down,Peer},S),
    ?assertEqual(#{},maps:get(active,Next)),
    ?assert(is_map(maps:get(startup,Next))),
    ?assertEqual(maps:get(encountered,S),maps:get(encountered,Next)),
    ?assertEqual(maps:get(held,S),maps:get(held,Next)).

accepted_neighbour_can_restore_without_a_new_search_handshake_test() ->
    Peer=binary:copy(<<"A">>,64),S=fixture(Peer),
    {noreply,Lost}=ba_neighbours:info({path_down,Peer},S),
    {noreply,Restored}=ba_neighbours:info({path_restored,Peer},Lost),
    ?assertEqual(#{Peer => true},maps:get(active,Restored)),
    ?assertEqual(done,maps:get(startup,Restored)),
    ?assertEqual(maps:get(encountered,S),maps:get(encountered,Restored)),
    ?assertEqual(maps:get(held,S),maps:get(held,Restored)).

restored_path_does_not_exceed_incoming_capacity_test() ->
    Peer=binary:copy(<<"A">>,64),S=fixture(Peer),
    Full=S#{active := #{<<"B">> => true,<<"C">> => true,<<"D">> => true}},
    ?assertEqual({noreply,Full},ba_neighbours:info({path_restored,Peer},Full)).

%% State outside an authorized Session isolates discovery transitions from
%% the separate persistence/gossip publication machinery.
fixture(Peer) ->
    (ba_neighbours:initial())#{id => <<"self">>,session => <<"test">>,state => test,
        primary => <<"unused">>,cap => <<"unused">>,target := 1,startup := done,
        active := #{Peer => true},encountered := [Peer],held => [<<"grant">>,<<"on_air">>]}.

failed_contacts_are_tried_last_and_expire_test() ->
    Now=1000,Failed=#{<<"A">> => Now+5,<<"C">> => Now},
    ?assertEqual([<<"B">>,<<"C">>,<<"D">>,<<"A">>],
        ba_neighbours:queue_order([<<"A">>,<<"B">>,<<"C">>,<<"D">>],Failed,Now)),
    ?assertEqual([<<"A">>,<<"B">>],ba_neighbours:queue_order([<<"A">>,<<"B">>],#{},Now)).

search_remembers_contacts_that_never_connected_test() ->
    Join= <<"search">>,Gone= <<"G">>,
    S=(fixture(<<"A">>))#{target := 4,startup := #{join => Join,tried => [Gone],peers => #{},
        ready => [],requested => #{},until => erlang:monotonic_time(millisecond)-1}},
    {noreply,Next}=ba_neighbours:info({search_tick,Join},S),
    #{failed := Failed}=Next,
    ?assert(maps:get(Gone,Failed)>erlang:monotonic_time(millisecond)),
    ?assertNot(is_map_key(<<"A">>,Failed)),
    %% Reception coming back after an outage clears what was learnt.
    {noreply,Back}=ba_neighbours:info({reception_event,<<"url">>,connected},Next),
    ?assertEqual(#{},maps:get(failed,Back)).

initial_join_spreads_callbacks_test() ->
    Start=#{queue => [a,b,c,d],tried => [],join => join,peers => #{}},
    S=#{searched => false,target => 7,active => #{},startup => Start},
    {[a,b,c],[d],Groups}=ba_neighbours:initial_groups(S),
    #{a := {A,2},b := {B,1},c := {C,1}}=Groups,
    ?assertEqual(3,length(lists:usort([A,B,C]))),
    Split=Start#{groups => Groups,contact => {undefined,1000,split},
                 peers := #{a => true,b => true,c => true,x => A,y => B}},
    ?assert(ba_neighbours:allows_callback(z,A,Split,999)),
    ?assertNot(ba_neighbours:allows_callback(z,B,Split,999)),
    ?assert(ba_neighbours:allows_callback(y,B,Split,999)),
    ?assertNot(ba_neighbours:allows_callback(c,A,Split,999)),
    ?assertNot(ba_neighbours:allows_callback(z,A,Split#{peers := #{x => A,y => A}},999)),
    ?assert(ba_neighbours:allows_callback(z,B,Split,1000)),
    ?assertNot(ba_neighbours:allows_callback(z,stale,Split,1000)),
    ?assertEqual(none,ba_neighbours:initial_groups(S#{searched := true})),
    ?assertEqual(none,ba_neighbours:initial_groups(S#{target := 4})),
    ?assertEqual(none,ba_neighbours:initial_groups(S#{startup := Start#{queue := [a,b]}})).
