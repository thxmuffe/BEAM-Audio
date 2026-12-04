-module(ba_direct_path_tests).
-include_lib("eunit/include/eunit.hrl").

an_unresponsive_ice_agent_cannot_break_gossip_status_test() ->
    Table=ets:new(ba_direct_path,[named_table,public]),
    Agent=spawn(fun() -> receive stop -> ok end end),
    try
        ets:insert(Table,{<<"peer">>,Agent}),
        ?assertEqual(unknown,ba_direct_path:route(<<"peer">>)),
        ets:insert(Table,{{route,<<"peer">>},direct}),
        ?assertEqual(direct,ba_direct_path:route(<<"peer">>))
    after exit(Agent,kill),ets:delete(Table) end.

old_route_read_cannot_label_a_restarted_path_test() ->
    Table=ets:new(ba_direct_path,[named_table,public]),
    Peer= <<"peer">>,Old=make_ref(),Current=make_ref(),
    S=#{paths => #{Peer => #{state => connected,route_request => Current}}},
    try
        ?assertEqual({noreply,S},ba_direct_path:handle_info({route_read,Peer,Old,server},S)),
        ?assertEqual(unknown,ba_direct_path:route(Peer)),
        {noreply,_}=ba_direct_path:handle_info({route_read,Peer,Current,direct},S),
        ?assertEqual(direct,ba_direct_path:route(Peer))
    after ets:delete(Table) end.

gossip_route_uses_the_selected_pair_not_available_turn_candidates_test() ->
    Ice=#{selected_pair_id => 1,checklist => #{1 => #{local_cand_id => 10,remote_cand_id => 20},
        2 => #{local_cand_id => 11,remote_cand_id => 21}},
        local_cands => #{10 => #{base => #{type => host}},11 => #{base => #{type => relay}}},
        remote_cands => #{20 => #{type => srflx},21 => #{type => relay}}},
    ?assertEqual(direct,ba_direct_path:selected_route(#{ice_agent => Ice})),
    ?assertEqual(server,ba_direct_path:selected_route(#{ice_agent => Ice#{selected_pair_id := 2}})),
    ?assertEqual(server,ba_direct_path:selected_route(#{ice_agent => Ice#{
        remote_cands := #{20 => #{type => relay}}}})),
    ?assertEqual(server,ba_direct_path:selected_route(#{ice_agent => Ice#{
        local_cands := #{10 => #{base => #{type => relay}}}}})),
    ?assertEqual(unknown,ba_direct_path:selected_route(#{ice_agent => Ice#{selected_pair_id := undefined}})).

late_public_candidate_survives_many_local_interfaces_test() ->
    Hosts=[iolist_to_binary(io_lib:format("~B 1 UDP ~B fe80::~B 50000 typ host",[N,2130000000-N,N]))
           || N <- lists:seq(1,8)],
    Public= <<"9 1 UDP 1693426431 185.11.210.42 56246 typ srflx raddr 0.0.0.0 rport 9">>,
    Wifi= <<"10 1 UDP 2120000000 10.16.6.141 56246 typ host">>,
    Kept=lists:foldl(fun(C,Cs) -> ba_direct_path:candidates([C|Cs]) end,[],Hosts++[Wifi,Public]),
    ?assert(lists:member(Public,Kept)),
    ?assert(lists:member(Wifi,Kept)),
    ?assertEqual(8,length(Kept)),
    ?assert(lists:sum([byte_size(C) || C <- Kept])=<640).

%% ICE offer and answer between two neighbours (ba_direct_path): what a setup from
%% the neighbour means for this side's path to it.
setup(U,To) -> #{<<"ufrag">> => U,<<"pwd">> => <<"p">>,<<"candidates">> => #{},<<"to">> => To}.
path(Local,Remote) ->
    maps:merge(#{agent => self(),state => checking,candidates => [],received => 0},
        maps:from_list([{local,Local} || Local=/=undefined]++[{remote,{Remote,<<"p">>}} || Remote=/=undefined])).

the_same_credentials_again_change_nothing_test() ->
    [?assertEqual(ignore,ba_direct_path:answer(Role,path(<<"mine">>,<<"theirs">>),setup(<<"theirs">>,To)))
        || Role <- [controlled,controlling],To <- [null,<<"mine">>,<<"old">>]].

the_controlled_side_follows_the_newest_offer_test() ->
    %% First offer, or a new one after the controller restarted: take it
    %% (ex_ice restarts this agent if it had other credentials).
    ?assertEqual(take,ba_direct_path:answer(controlled,path(<<"mine">>,undefined),setup(<<"offer">>,null))),
    ?assertEqual(take,ba_direct_path:answer(controlled,path(<<"mine">>,<<"offer">>),setup(<<"new offer">>,null))),
    ?assertEqual(take,ba_direct_path:answer(controlled,path(undefined,undefined),setup(<<"offer">>,null))).

the_controller_takes_only_answers_to_its_current_agent_test() ->
    ?assertEqual(take,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"mine">>))),
    %% An answer to an older agent, or one sent before the offer arrived.
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"old">>))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(undefined,undefined),setup(<<"answer">>,null))).

new_credentials_answering_the_current_agent_mean_a_restart_test() ->
    %% The other side restarted after it answered: offer again, once. Its
    %% answer then reaches an agent without remote credentials and is taken.
    ?assertEqual(restart,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"restarted">>,<<"mine">>))),
    ?assertEqual(take,ba_direct_path:answer(controlling,path(<<"new">>,undefined),setup(<<"next">>,<<"new">>))).

%% The controlled side's network changed and it started over: new credentials
%% that answer nothing. A controller that had its answer offers again, once;
%% before it had any answer, such a setup is still not an answer.
a_controlled_side_that_starts_over_gets_a_new_offer_test() ->
    ?assertEqual(restart,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"fresh">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"answer">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"fresh">>,null))).

%% Gossip paths use the same STUN and TURN servers as audio: a relay carries the
%% path on networks that allow no direct one (isolated Wi-Fi, carrier NAT).
turn_servers_reach_ice_test() ->
    Old=application:get_env(ba_device,direct_stun_urls),
    Owned=case ets:whereis(ba_turn) of undefined -> ets:new(ba_turn,[named_table,public,set]),true;_ -> false end,
    try
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example.invalid:19302">>]),
        ok=ba_reception_sup:turn(<<"test">>,[#{host => <<"turn.example.invalid">>,port => 3478,
            username => <<"user">>,password => <<"secret">>,expires => erlang:system_time(second)+600}]),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>},
                      #{urls => <<"turn:turn.example.invalid:3478?transport=udp">>,username => <<"user">>,credential => <<"secret">>}],
                     ba_direct_path:ice_servers())
    after
        ets:delete(ba_turn,<<"test">>),
        [ets:delete(ba_turn) || Owned],
        case Old of {ok,V} -> application:set_env(ba_device,direct_stun_urls,V);
            undefined -> application:unset_env(ba_device,direct_stun_urls) end
    end.
