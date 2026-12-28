-module(swarm_direct_path_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1,handle_call/3,handle_cast/2]).

%% A control-only ICE stand-in: the tests drive state notifications directly.
init([]) -> {ok,#{}}.
handle_call(_,_,S) -> {reply,ok,S}.
handle_cast(_,S) -> {noreply,S}.

reconnecting_neighbour_frees_its_slot_and_has_a_deadline_test() ->
    with_connected_neighbour(fun(Peer,Agent,S) ->
        {noreply,Next}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,checking}},S),
        ?assertNot(swarm_direct_path:connected(Peer)),
        ?assert(swarm_direct_path:setting_up(Peer)),
        ?assert(ets:member(swarm_direct_path,{neighbour,Peer})),
        #{Peer := #{state := checking,expiry := Ref}}=maps:get(paths,Next),
        ?assert(is_reference(Ref)),
        receive {path_down,Peer} -> ok after 0 -> error(neighbour_slot_not_released) end,
        %% An accepted relationship must not exempt a stalled restart.
        {noreply,Expired}=swarm_direct_path:handle_info({timeout,Ref,{path_expired,Peer,Agent}},Next),
        ?assertEqual(#{},maps:get(paths,Expired)),
        ?assertNot(ets:member(swarm_direct_path,{neighbour,Peer}))
    end).

reconnected_neighbour_restores_acceptance_and_ignores_old_deadline_test() ->
    with_connected_neighbour(fun(Peer,Agent,S) ->
        {noreply,Pending}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,checking}},S),
        #{Peer := #{expiry := Ref}}=maps:get(paths,Pending),
        receive {path_down,Peer} -> ok after 0 -> error(no_path_down) end,
        {noreply,Ready}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,connected}},Pending),
        ?assert(swarm_direct_path:connected(Peer)),
        ?assertNot(swarm_direct_path:setting_up(Peer)),
        ?assertNot(maps:is_key(expiry,maps:get(Peer,maps:get(paths,Ready)))),
        receive {path_restored,Peer} -> ok after 0 -> error(no_restoration) end,
        ?assertEqual({noreply,Ready},swarm_direct_path:handle_info({timeout,Ref,{path_expired,Peer,Agent}},Ready))
    end).

ice_failure_releases_an_accepted_neighbour_test() ->
    with_connected_neighbour(fun(Peer,Agent,S) ->
        {noreply,Next}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,failed}},S),
        ?assertEqual(#{},maps:get(paths,Next)),
        ?assertNot(swarm_direct_path:connected(Peer)),
        receive {path_down,Peer} -> ok after 0 -> error(no_failure_notification) end
    end).

%% The network changed under a working neighbour: both roles start a fresh
%% agent that may use a relay at once. A path still being tried earns none.
network_change_offers_a_relay_to_a_working_neighbour_test_() ->
    [{timeout,20,fun() -> network_change(Id,Neighbour) end} ||
        Id <- [binary:copy(<<"0">>,64),binary:copy(<<"F">>,64)],Neighbour <- [true,false]].
network_change(Id,Neighbour) ->
    Owned=[T || T <- [swarm_turn,swarm_turn_need],ets:whereis(T)=:=undefined],
    [ets:new(T,[named_table,public,set]) || T <- Owned],
    ok=swarm_reception_sup:turn(<<"test">>,[#{host => <<"127.0.0.1">>,port => 9,username => <<"u">>,
        password => <<"p">>,expires => erlang:system_time(second)+600}]),
    try with_connected_neighbour(fun(Peer,Agent,#{paths := Paths}=S) ->
        ets:delete(swarm_turn_need,Peer),
        #{Peer := Path}=Paths,
        {noreply,Next}=swarm_direct_path:handle_cast(network_changed,
            S#{id => Id,paths := #{Peer => Path#{neighbour := Neighbour}}}),
        #{Peer := #{agent := Fresh,neighbour := Kept}}=maps:get(paths,Next),
        ?assertNotEqual(Agent,Fresh),
        ?assertEqual(Neighbour,Kept),
        ?assertEqual(Neighbour,swarm_reception_sup:turn_servers(Peer)=/=[]),
        unlink(Fresh),'Elixir.ExICE.ICEAgent':stop(Fresh)
    end)
    after
        ets:delete(swarm_turn,<<"test">>),ets:delete(swarm_turn_need,binary:copy(<<"A">>,64)),
        [ets:delete(T) || T <- Owned]
    end.

with_connected_neighbour(Fun) ->
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(swarm_direct_path_state),
    Table=ets:new(swarm_direct_path,[named_table,public]),
    true=register(swarm_session,self()),
    {ok,Agent}=gen_server:start(?MODULE,[],[]),Peer=binary:copy(<<"A">>,64),
    Path=#{agent => Agent,state => connected,neighbour => true,via => reception,
           received => 0,candidates => [],route_request => make_ref()},
    ets:insert(Table,[{Peer,Agent},{{neighbour,Peer},true}]),
    try Fun(Peer,Agent,#{paths => #{Peer => Path},agents => #{Agent => Peer}})
    after
        unregister(swarm_session),ets:delete(Table),
        gen_server:stop(Graph),
        try gen_server:stop(Agent) catch exit:_ -> ok end,
        receive {path_down,Peer} -> ok after 0 -> ok end
    end.

an_unresponsive_ice_agent_cannot_break_gossip_status_test() ->
    Table=ets:new(swarm_direct_path,[named_table,public]),
    Agent=spawn(fun() -> receive stop -> ok end end),
    try
        ets:insert(Table,{<<"peer">>,Agent}),
        ?assertEqual(unknown,swarm_direct_path:route(<<"peer">>)),
        ets:insert(Table,{{route,<<"peer">>},direct}),
        ?assertEqual(direct,swarm_direct_path:route(<<"peer">>))
    after exit(Agent,kill),ets:delete(Table) end.

old_route_read_cannot_label_a_restarted_path_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(swarm_direct_path_state),
    Table=ets:new(swarm_direct_path,[named_table,public]),
    Peer= <<"peer">>,Old=make_ref(),Current=make_ref(),
    S=#{paths => #{Peer => #{state => connected,route_request => Current}}},
    try
        ?assertEqual({noreply,S},swarm_direct_path:handle_info({route_read,Peer,Old,server},S)),
        ?assertEqual(unknown,swarm_direct_path:route(Peer)),
        {noreply,_}=swarm_direct_path:handle_info({route_read,Peer,Current,direct},S),
        ?assertEqual(direct,swarm_direct_path:route(Peer))
    after ets:delete(Table),gen_server:stop(Graph) end.

gossip_route_uses_the_selected_pair_not_available_turn_candidates_test() ->
    Ice=#{selected_pair_id => 1,checklist => #{1 => #{local_cand_id => 10,remote_cand_id => 20},
        2 => #{local_cand_id => 11,remote_cand_id => 21}},
        local_cands => #{10 => #{base => #{type => host}},11 => #{base => #{type => relay}}},
        remote_cands => #{20 => #{type => srflx},21 => #{type => relay}}},
    ?assertEqual(direct,swarm_direct_path:selected_route(#{ice_agent => Ice})),
    ?assertEqual(server,swarm_direct_path:selected_route(#{ice_agent => Ice#{selected_pair_id := 2}})),
    ?assertEqual(server,swarm_direct_path:selected_route(#{ice_agent => Ice#{
        remote_cands := #{20 => #{type => relay}}}})),
    ?assertEqual(server,swarm_direct_path:selected_route(#{ice_agent => Ice#{
        local_cands := #{10 => #{base => #{type => relay}}}}})),
    ?assertEqual(unknown,swarm_direct_path:selected_route(#{ice_agent => Ice#{selected_pair_id := undefined}})).

late_public_candidate_survives_many_local_interfaces_test() ->
    Hosts=[iolist_to_binary(io_lib:format("~B 1 UDP ~B fe80::~B 50000 typ host",[N,2130000000-N,N]))
           || N <- lists:seq(1,8)],
    Public= <<"9 1 UDP 1693426431 185.11.210.42 56246 typ srflx raddr 0.0.0.0 rport 9">>,
    Wifi= <<"10 1 UDP 2120000000 10.16.6.141 56246 typ host">>,
    Kept=lists:foldl(fun(C,Cs) -> swarm_direct_path:candidates([C|Cs]) end,[],Hosts++[Wifi,Public]),
    ?assert(lists:member(Public,Kept)),
    ?assert(lists:member(Wifi,Kept)),
    ?assertEqual(8,length(Kept)),
    ?assert(lists:sum([byte_size(C) || C <- Kept])=<640).

%% ICE offer and answer between two neighbours (swarm_direct_path): what a setup from
%% the neighbour means for this side's path to it.
setup(U,To) -> #{<<"ufrag">> => U,<<"pwd">> => <<"p">>,<<"candidates">> => #{},<<"to">> => To}.
path(Local,Remote) ->
    maps:merge(#{agent => self(),state => checking,candidates => [],received => 0},
        maps:from_list([{local,Local} || Local=/=undefined]++[{remote,{Remote,<<"p">>}} || Remote=/=undefined])).

the_same_credentials_again_change_nothing_test() ->
    [?assertEqual(ignore,swarm_direct_path:answer(Role,path(<<"mine">>,<<"theirs">>),setup(<<"theirs">>,To)))
        || Role <- [controlled,controlling],To <- [null,<<"mine">>,<<"old">>]].

the_controlled_side_follows_the_newest_offer_test() ->
    %% First offer, or a new one after the controller restarted: take it
    %% (ex_ice restarts this agent if it had other credentials).
    ?assertEqual(take,swarm_direct_path:answer(controlled,path(<<"mine">>,undefined),setup(<<"offer">>,null))),
    ?assertEqual(take,swarm_direct_path:answer(controlled,path(<<"mine">>,<<"offer">>),setup(<<"new offer">>,null))),
    ?assertEqual(take,swarm_direct_path:answer(controlled,path(undefined,undefined),setup(<<"offer">>,null))).

the_controller_takes_only_answers_to_its_current_agent_test() ->
    ?assertEqual(take,swarm_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"mine">>))),
    %% An answer to an older agent, or a setup before this side has an offer.
    ?assertEqual(ignore,swarm_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"old">>))),
    ?assertEqual(ignore,swarm_direct_path:answer(controlling,path(undefined,undefined),setup(<<"answer">>,null))).

new_credentials_answering_the_current_agent_mean_a_restart_test() ->
    %% The other side restarted after it answered: offer again, once. Its
    %% answer then reaches an agent without remote credentials and is taken.
    ?assertEqual(restart,swarm_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"restarted">>,<<"mine">>))),
    ?assertEqual(take,swarm_direct_path:answer(controlling,path(<<"new">>,undefined),setup(<<"next">>,<<"new">>))).

%% The controlled side's network changed and it started over: new credentials
%% that answer nothing. A controller that had its answer restarts and offers
%% again, once. One still waiting repeats its offer, which the other side takes;
%% ignoring it left both waiting for the setup deadline.
a_controlled_side_that_starts_over_gets_a_new_offer_test() ->
    ?assertEqual(restart,swarm_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"fresh">>,null))),
    ?assertEqual(ignore,swarm_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"answer">>,null))),
    ?assertEqual(offer,swarm_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"fresh">>,null))),
    ?assertEqual(take,swarm_direct_path:answer(controlled,path(<<"fresh">>,undefined),setup(<<"mine">>,null))),
    ?assertEqual(ignore,swarm_direct_path:answer(controlled,path(<<"fresh">>,<<"mine">>),setup(<<"mine">>,null))).

%% Gossip paths use the same STUN and TURN servers as audio: a relay carries the
%% path on networks that allow no direct one (isolated Wi-Fi, carrier NAT). It is
%% offered only to a Peer an earlier try failed with: relay ports are scarce.
turn_servers_reach_ice_test() ->
    Old=application:get_env(ba_device,direct_stun_urls),
    Owned=case ets:whereis(swarm_turn) of undefined -> ets:new(swarm_turn,[named_table,public,set]),true;_ -> false end,
    OwnedNeed=case ets:whereis(swarm_turn_need) of undefined -> ets:new(swarm_turn_need,[named_table,public,set]),true;_ -> false end,
    try
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example.invalid:19302">>]),
        ok=swarm_reception_sup:turn(<<"test">>,[#{host => <<"turn.example.invalid">>,port => 3478,
            username => <<"user">>,password => <<"secret">>,expires => erlang:system_time(second)+600}]),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>}],swarm_direct_path:ice_servers(<<"peer">>)),
        ok=swarm_reception_sup:relay_needed(<<"peer">>),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>},
                      #{urls => <<"turn:turn.example.invalid:3478?transport=udp">>,username => <<"user">>,credential => <<"secret">>}],
                     swarm_direct_path:ice_servers(<<"peer">>)),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>}],swarm_direct_path:ice_servers(<<"other">>))
    after
        ets:delete(swarm_turn,<<"test">>),
        [ets:delete(swarm_turn) || Owned],[ets:delete(swarm_turn_need) || OwnedNeed],
        case Old of {ok,V} -> application:set_env(ba_device,direct_stun_urls,V);
            undefined -> application:unset_env(ba_device,direct_stun_urls) end
    end.

%% Inject the iPhone's socket event into an actual ExICE owner. A late
%% notification must not take down a replacement socket.
udp_disconnect_stops_current_agent_test() ->
    {ok,A}=swarm_ice_agent:start_link([{role,controlling}]),
    Ref=monitor(process,A),
    try
        A!{udp_error,make_ref(),enotconn},
        {ok,_,_}='Elixir.ExICE.ICEAgent':get_local_credentials(A),
        {ok,Socket}=gen_udp:open(0,[{ip,{127,0,0,1}}]),
        ok=gen_udp:controlling_process(Socket,A),
        sys:replace_state(A,fun(#{ice_agent := Ice}=S) -> S#{ice_agent := Ice#{sockets := [Socket]}} end),
        A!{udp_error,Socket,enotconn},
        receive {'DOWN',Ref,process,A,normal} -> ok after 2000 -> error(agent_did_not_stop) end,
        ?assertMatch({error,_},inet:sockname(Socket))
    after
        demonitor(Ref,[flush]),
        try gen_server:stop(A) catch exit:_ -> ok end
    end.
