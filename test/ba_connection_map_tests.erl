-module(ba_connection_map_tests).
-include_lib("eunit/include/eunit.hrl").

reports_one_sided_edges_in_a_local_graph_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"attempt">>,true,7)]),
    {ok,Graph}=ba_connection_map:merge([A]),
    ?assertMatch(#{neighbour_graph := #{nodes := [<<"a">>,<<"b">>],
        edges := [#{a := <<"a">>,b := <<"b">>,reported_by := [<<"a">>]}]},
        stream_graph := #{nodes := [<<"a">>,<<"b">>],
        edges := [#{open := false,held := true,audio_sent := 7,receiver_endpoint := null}]}},Graph).

joins_media_endpoints_by_direction_and_attempt_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"match">>,false,9)]),
    B=snapshot(<<"b">>,[<<"a">>],[endpoint(<<"receiver">>,<<"a">>,<<"match">>,false,0),
                                  endpoint(<<"receiver">>,<<"a">>,<<"other">>,false,0)]),
    {ok,Graph}=ba_connection_map:merge([B,A]),
    ?assertMatch(#{neighbour_graph := #{edges := [#{reported_by := [<<"a">>,<<"b">>]}]},
        stream_graph := #{edges := [
            #{provider := <<"a">>,listener := <<"b">>,attempt := <<"match">>,open := true,audio_sent := 9},
            #{provider := <<"a">>,listener := <<"b">>,attempt := <<"other">>,open := false,held := null}
        ]}},Graph).

rejects_snapshots_from_different_sessions_test() ->
    A=snapshot(<<"a">>,[],[]),
    B=(snapshot(<<"b">>,[],[]))#{<<"session">> := <<"other">>},
    ?assertEqual({error,mixed_sessions},ba_connection_map:merge([A,B])).

graph_statistics_count_paths_in_nodes_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"ab">>,false,9)]),
    B=snapshot(<<"b">>,[<<"a">>,<<"c">>],[endpoint(<<"receiver">>,<<"a">>,<<"ab">>,false,0),
        endpoint(<<"provider">>,<<"c">>,<<"bc">>,false,9)]),
    C=snapshot(<<"c">>,[<<"b">>,<<"d">>],[endpoint(<<"receiver">>,<<"b">>,<<"bc">>,false,0),
        endpoint(<<"provider">>,<<"d">>,<<"cd">>,true,0)]),
    D=snapshot(<<"d">>,[<<"c">>],[endpoint(<<"receiver">>,<<"c">>,<<"cd">>,false,0)]),
    {ok,#{stats := Stats}}=ba_connection_map:merge([A,B,C,D]),
    ?assertMatch(#{neighbour_connections := 3,stream_connections := 3,open_streams := 3,held_streams := 1,
        neighbour_path_nodes := #{min := 2,max := 4},active_stream_path_nodes := #{min := 2,max := 3}},Stats).

server_routed_gossip_is_visible_and_excluded_from_direct_paths_test() ->
    A=(snapshot(<<"a">>,[<<"b">>],[]))#{<<"relayed">> => [<<"b">>,<<"c">>]},
    {ok,Graph}=ba_connection_map:merge([A]),
    ?assertMatch(#{neighbour_graph := #{nodes := [<<"a">>,<<"b">>,<<"c">>],
        edges := [#{b := <<"b">>,route := direct},#{b := <<"c">>,route := server}]},
        stats := #{neighbour_connections := 2,neighbour_path_nodes := #{min := 2,max := 2}}},Graph),
    Legacy=maps:remove(stats,Graph),
    ?assertEqual(maps:get(stats,Graph),ba_connection_map:statistics(
        json:decode(iolist_to_binary(json:encode(Legacy))))).

snapshot(Device,Direct,Media) ->
    #{<<"device">> => Device,<<"session">> => <<"session">>,<<"direct">> => Direct,
      <<"neighbours">> => Direct,<<"media">> => Media,<<"at_us">> => 1,<<"errors">> => []}.

endpoint(Role,Peer,Attempt,Held,Sent) ->
    #{<<"role">> => Role,<<"peer">> => Peer,<<"attempt">> => Attempt,<<"ssrc">> => 1,
      <<"open">> => true,<<"connected">> => true,<<"held">> => Held,
      <<"native">> => [#{<<"audio_sent">> => Sent,<<"audio_send_errors">> => 0}]}.
