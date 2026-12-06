-module(ba_neighbours_tests).
-include_lib("eunit/include/eunit.hrl").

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
