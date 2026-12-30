-module(swarm_link_tests).
-include_lib("eunit/include/eunit.hrl").

gossip_route_uses_the_selected_pair_not_available_turn_candidates_test() ->
    Ice=#{selected_pair_id => 1,checklist => #{1 => #{local_cand_id => 10,remote_cand_id => 20},
        2 => #{local_cand_id => 11,remote_cand_id => 21}},
        local_cands => #{10 => #{base => #{type => host}},11 => #{base => #{type => relay}}},
        remote_cands => #{20 => #{type => srflx},21 => #{type => relay}}},
    ?assertEqual(direct,swarm_link:selected_route(#{ice_agent => Ice})),
    ?assertEqual(server,swarm_link:selected_route(#{ice_agent => Ice#{selected_pair_id := 2}})),
    ?assertEqual(server,swarm_link:selected_route(#{ice_agent => Ice#{
        remote_cands := #{20 => #{type => relay}}}})),
    ?assertEqual(server,swarm_link:selected_route(#{ice_agent => Ice#{
        local_cands := #{10 => #{base => #{type => relay}}}}})),
    ?assertEqual(unknown,swarm_link:selected_route(#{ice_agent => Ice#{selected_pair_id := undefined}})).

same_network_is_local_however_the_address_was_learned_test() ->
    Route=fun(Type,Address) ->
        swarm_link:selected_route(#{ice_agent => #{selected_pair_id => 1,
            checklist => #{1 => #{local_cand_id => 1,remote_cand_id => 2}},
            local_cands => #{1 => #{base => #{type => host,address => {192,168,1,2}}}},
            remote_cands => #{2 => #{type => Type,address => Address}}}})
    end,
    ?assertEqual(local,Route(host,{192,168,1,3})),
    ?assertEqual(local,Route(prflx,{192,168,1,3})),
    ?assertEqual(direct,Route(prflx,{203,0,113,7})).

late_public_candidate_survives_many_local_interfaces_test() ->
    Hosts=[iolist_to_binary(io_lib:format("~B 1 UDP ~B fe80::~B 50000 typ host",[N,2130000000-N,N]))
           || N <- lists:seq(1,8)],
    Public= <<"9 1 UDP 1693426431 185.11.210.42 56246 typ srflx raddr 0.0.0.0 rport 9">>,
    Wifi= <<"10 1 UDP 2120000000 10.16.6.141 56246 typ host">>,
    Kept=lists:foldl(fun(C,Cs) -> swarm_link:candidates([C|Cs]) end,[],Hosts++[Wifi,Public]),
    ?assert(lists:member(Public,Kept)),
    ?assert(lists:member(Wifi,Kept)),
    ?assertEqual(8,length(Kept)),
    ?assert(lists:sum([byte_size(C) || C <- Kept])=<640).

%% ICE offer and answer between two neighbours (swarm_link): what a setup from
%% the neighbour means for this side's path to it.
setup(U,To) -> #{<<"ufrag">> => U,<<"pwd">> => <<"p">>,<<"candidates">> => #{},<<"to">> => To}.
path(Local,Remote) ->
    maps:merge(#{agent => self(),state => checking,candidates => [],received => 0},
        maps:from_list([{local,Local} || Local=/=undefined]++[{remote,{Remote,<<"p">>}} || Remote=/=undefined])).

the_same_credentials_again_change_nothing_test() ->
    [?assertEqual(ignore,swarm_link:answer(Role,path(<<"mine">>,<<"theirs">>),setup(<<"theirs">>,To)))
        || Role <- [controlled,controlling],To <- [null,<<"mine">>,<<"old">>]].

the_controlled_side_follows_the_newest_offer_test() ->
    %% First offer, or a new one after the controller restarted: take it
    %% (ex_ice restarts this agent if it had other credentials).
    ?assertEqual(take,swarm_link:answer(controlled,path(<<"mine">>,undefined),setup(<<"offer">>,null))),
    ?assertEqual(take,swarm_link:answer(controlled,path(<<"mine">>,<<"offer">>),setup(<<"new offer">>,null))),
    ?assertEqual(take,swarm_link:answer(controlled,path(undefined,undefined),setup(<<"offer">>,null))).

the_controller_takes_only_answers_to_its_current_agent_test() ->
    ?assertEqual(take,swarm_link:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"mine">>))),
    %% An answer to an older agent, or a setup before this side has an offer.
    ?assertEqual(ignore,swarm_link:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"old">>))),
    ?assertEqual(ignore,swarm_link:answer(controlling,path(undefined,undefined),setup(<<"answer">>,null))).

new_credentials_answering_the_current_agent_mean_a_restart_test() ->
    %% The other side restarted after it answered: offer again, once. Its
    %% answer then reaches an agent without remote credentials and is taken.
    ?assertEqual(restart,swarm_link:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"restarted">>,<<"mine">>))),
    ?assertEqual(take,swarm_link:answer(controlling,path(<<"new">>,undefined),setup(<<"next">>,<<"new">>))).

%% The controlled side's network changed and it started over: new credentials
%% that answer nothing. A controller that had its answer restarts and offers
%% again, once. One still waiting repeats its offer, which the other side takes;
%% ignoring it left both waiting for the setup deadline.
a_controlled_side_that_starts_over_gets_a_new_offer_test() ->
    ?assertEqual(restart,swarm_link:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"fresh">>,null))),
    ?assertEqual(ignore,swarm_link:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"answer">>,null))),
    ?assertEqual(offer,swarm_link:answer(controlling,path(<<"mine">>,undefined),setup(<<"fresh">>,null))),
    ?assertEqual(take,swarm_link:answer(controlled,path(<<"fresh">>,undefined),setup(<<"mine">>,null))),
    ?assertEqual(ignore,swarm_link:answer(controlled,path(<<"fresh">>,<<"mine">>),setup(<<"mine">>,null))).

%% A server that never answers must not hold back this side's setup.
a_setup_does_not_wait_for_gathering_forever_test() ->
    Round=make_ref(),
    Link=(path(undefined,undefined))#{state := gathering,candidates := [<<"c">>],credentials => {<<"mine">>,<<"p">>},round => Round},
    ?assertEqual({ignore,Link},swarm_link:event({gather_deadline,make_ref()},Link)),
    {ready,Ready}=swarm_link:event({gather_deadline,Round},Link),
    ?assertMatch({ok,#{<<"ufrag">> := <<"mine">>}},swarm_link:setup(Ready)),
    %% Gathering that ends later changes nothing, and a finished one ignores the deadline.
    ?assertEqual({ignore,Ready},swarm_link:event({gathering_state_change,complete},Ready)),
    {ready,Complete}=swarm_link:event({gathering_state_change,complete},Link),
    ?assertEqual({ignore,Complete},swarm_link:event({gather_deadline,Round},Complete)).

local_selected_pair_test() ->
    Route=fun(Type,Remote) ->
        Ice=#{selected_pair_id => 1,checklist => #{1 => #{local_cand_id => a,remote_cand_id => b}},
              local_cands => #{a => #{base => #{type => host,address => {192,168,1,7}}}},
              remote_cands => #{b => #{type => Type,address => Remote}}},
        swarm_link:selected_route(#{ice_agent => Ice})
    end,
    ?assertEqual(local,Route(host,{192,168,1,8})),
    ?assertEqual(direct,Route(host,{192,168,2,8})),
    ?assertEqual(direct,Route(srflx,{192,168,1,8})),
    ?assertEqual(server,Route(relay,{192,168,1,8})).
