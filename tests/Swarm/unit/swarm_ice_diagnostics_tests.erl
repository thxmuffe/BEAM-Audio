-module(swarm_ice_diagnostics_tests).
-include_lib("eunit/include/eunit.hrl").

separates_stun_checks_from_data_and_omits_private_fields_test() ->
    L=#{id => 1,type => host,address => {10,0,0,1},transport => udp,port => 4567},
    R=#{id => 2,type => srflx,address => {198,51,100,1},transport => udp,port => 9876},
    P=#{local_cand_id => 1,remote_cand_id => 2,state => succeeded,'valid?' => true,
        'nominated?' => false,requests_sent => 3,responses_received => 1,priority => 10},
    Stats=#{state => connected,role => controlling,local_ufrag => <<"secret">>,
        packets_sent => 4,packets_received => 0,local_candidates => [L],remote_candidates => [R],
        candidate_pairs => [P,P#{state := failed,'valid?' := false}]},
    View=swarm_ice_diagnostics:summary(Stats),
    ?assertEqual(#{<<"host:udp:ipv4">> => 1},maps:get(local_candidates,View)),
    ?assertEqual(#{<<"srflx:udp:ipv4">> => 1},maps:get(remote_candidates,View)),
    ?assertEqual(1,maps:get(valid_pairs,View)),
    ?assertEqual(6,maps:get(requests_sent,maps:get(checks,View))),
    ?assertEqual(0,maps:get(packets_received,View)),
    [Pair]=maps:get(working_pairs,View),
    ?assertNot(maps:is_key(local,Pair)),
    ?assertNot(maps:is_key(packets_sent,Pair)),
    ?assertNot(maps:is_key(packets_discarded_on_send,maps:get(checks,View))),
    ?assertEqual(<<"srflx:udp:ipv4">>,maps:get(remote,Pair)),
    Encoded=iolist_to_binary(json:encode(View)),
    [?assertEqual(nomatch,binary:match(Encoded,Text)) || Text <- [<<"secret">>,<<"198.51">>,<<"4567">>]].

limits_pair_details_but_counts_all_checks_test() ->
    P=#{local_cand_id => 1,remote_cand_id => 2,state => succeeded,'valid?' => true,
        requests_sent => 2},
    V=swarm_ice_diagnostics:summary(#{local_candidates => [],remote_candidates => [],
        candidate_pairs => lists:duplicate(10,P)}),
    ?assertEqual(4,length(maps:get(working_pairs,V))),
    ?assertEqual(20,maps:get(requests_sent,maps:get(checks,V))).
