-module(swarm_direct_path_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1,handle_call/3,handle_cast/2]).

%% A control-only ICE stand-in: the tests drive state notifications directly.
init([]) -> {ok,#{}}.
handle_call(get_local_credentials,_,S) -> {reply,{ok,<<"new">>,<<"secret">>},S};
handle_call(_,_,S) -> {reply,ok,S}.
handle_cast(_,S) -> {noreply,S}.

reconnecting_neighbour_frees_its_slot_and_has_a_deadline_test() ->
    with_connected_neighbour(fun(Peer,Agent,S) ->
        {noreply,Next}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,checking}},S),
        ?assertNot(swarm_direct_path:connected(Peer)),
        ?assert(swarm_direct_path:setting_up(Peer)),
        ?assert(ets:member(swarm_direct_path,{neighbour,Peer})),
        #{Peer := #{link := #{state := checking},expiry := Ref}}=maps:get(paths,Next),
        ?assert(is_reference(Ref)),
        receive {path_down,Peer} -> ok after 0 -> error(neighbour_slot_not_released) end,
        %% An accepted relationship must not exempt a stalled restart.
        {noreply,Expired}=swarm_direct_path:handle_info({timeout,Ref,{path_expired,Peer}},Next),
        ?assertEqual(#{},maps:get(paths,Expired)),
        ?assert(swarm_direct_path:cooling(Peer,erlang:monotonic_time(millisecond),Expired)),
        [?assertEqual({noreply,Expired},swarm_direct_path:handle_cast(M,Expired))
            || M <- [{probe,Peer},{callback,Peer,search}]],
        {noreply,Changed}=swarm_direct_path:handle_cast(network_changed,Expired),
        ?assertNot(swarm_direct_path:cooling(Peer,erlang:monotonic_time(millisecond),Changed)),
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
        ?assertEqual({noreply,Ready},swarm_direct_path:handle_info({timeout,Ref,{path_expired,Peer}},Ready))
    end).

ice_failure_releases_an_accepted_neighbour_test() ->
    with_connected_neighbour(fun(Peer,Agent,S) ->
        {noreply,Next}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,failed}},S),
        ?assertEqual(#{},maps:get(paths,Next)),
        ?assertNot(swarm_direct_path:cooling(Peer,erlang:monotonic_time(millisecond),Next)),
        ?assertNot(swarm_direct_path:connected(Peer)),
        receive {path_down,Peer} -> ok after 0 -> error(no_failure_notification) end
    end).

%% The other side started over (its network changed): this side restarts the
%% link, hands out a new offer without naming a route, and restores the neighbour.
a_restarted_peer_gets_a_new_offer_and_is_restored_test() ->
    with_connected_neighbour(fun(Peer,Agent,#{paths := Paths}=S) ->
        %% Receive what the path owner hands to gossip.
        Previous=whereis(swarm_gossip),
        [unregister(swarm_gossip) || is_pid(Previous)],
        Test=self(),
        Gossip=spawn_link(fun() -> receive Cast -> Test ! Cast end end),
        true=register(swarm_gossip,Gossip),
        try
            #{Peer := #{link := Link}=Path}=Paths,
            Answered=Path#{link := Link#{local => <<"mine">>,pwd => <<"p">>,remote => {<<"theirs">>,<<"p">>}}},
            {noreply,Restarted}=swarm_direct_path:handle_cast(
                {setup,Peer,#{<<"ufrag">> => <<"fresh">>,<<"pwd">> => <<"p">>,<<"candidates">> => #{},<<"to">> => null}},
                S#{paths := Paths#{Peer => Answered}}),
            ?assertNot(swarm_direct_path:connected(Peer)),
            receive {path_down,Peer} -> ok after 0 -> error(neighbour_slot_not_released) end,
            {noreply,Offered}=swarm_direct_path:handle_info({ex_ice,Agent,{gathering_state_change,complete}},Restarted),
            receive {'$gen_cast',{path,Peer,#{<<"ufrag">> := <<"new">>,<<"to">> := null},none}} -> ok
            after 1000 -> error(no_offer) end,
            {noreply,_}=swarm_direct_path:handle_info({ex_ice,Agent,{connection_state_change,connected}},Offered),
            ?assert(swarm_direct_path:connected(Peer)),
            receive {path_restored,Peer} -> ok after 0 -> error(no_restoration) end
        after
            [unregister(swarm_gossip) || whereis(swarm_gossip)=:=Gossip],
            [register(swarm_gossip,Previous) || is_pid(Previous),is_process_alive(Previous)]
        end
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
        #{Peer := #{link := #{agent := Fresh},neighbour := Kept}}=maps:get(paths,Next),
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
    true=register(swarm_membership,self()),
    {ok,Agent}=gen_server:start(?MODULE,[],[]),Peer=binary:copy(<<"A">>,64),
    Path=#{link => #{agent => Agent,role => controlling,state => connected,candidates => []},
           neighbour => true,search => none,received => 0,route_request => make_ref()},
    ets:insert(Table,[{Peer,Agent},{{neighbour,Peer},true}]),
    try Fun(Peer,Agent,#{paths => #{Peer => Path},handles => #{Agent => Peer}})
    after
        unregister(swarm_membership),ets:delete(Table),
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
    S=#{paths => #{Peer => #{link => #{state => connected},route_request => Current}}},
    try
        ?assertEqual({noreply,S},swarm_direct_path:handle_info({route_read,Peer,Old,server},S)),
        ?assertEqual(unknown,swarm_direct_path:route(Peer)),
        {noreply,_}=swarm_direct_path:handle_info({route_read,Peer,Current,direct},S),
        {direct,Age}=swarm_direct_path:route_sample(Peer),
        ?assert(is_integer(Age) andalso Age>=0),
        ?assertEqual(direct,swarm_direct_path:route(Peer))
    after ets:delete(Table),gen_server:stop(Graph) end.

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
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>}],swarm_network_events:ice_servers(<<"peer">>)),
        ok=swarm_reception_sup:relay_needed(<<"peer">>),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>},
                      #{urls => <<"turn:turn.example.invalid:3478?transport=udp">>,username => <<"user">>,credential => <<"secret">>}],
                     swarm_network_events:ice_servers(<<"peer">>)),
        ?assertEqual([#{urls => <<"stun:stun.example.invalid:19302">>}],swarm_network_events:ice_servers(<<"other">>))
    after
        ets:delete(swarm_turn,<<"test">>),
        [ets:delete(swarm_turn) || Owned],[ets:delete(swarm_turn_need) || OwnedNeed],
        case Old of {ok,V} -> application:set_env(ba_device,direct_stun_urls,V);
            undefined -> application:unset_env(ba_device,direct_stun_urls) end
    end.

%% Inject the iPhone's socket event into an actual ExICE owner. A late
%% notification must not take down a replacement socket.
%% An offer from the other side is taken during the wait; the wait's history stays.
incoming_setup_ends_the_wait_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(swarm_direct_path_state),
    Table=ets:new(swarm_direct_path,[named_table,public]),
    Owned=[T || T <- [swarm_turn,swarm_turn_need],ets:whereis(T)=:=undefined],
    [ets:new(T,[named_table,public,set]) || T <- Owned],
    Peer=binary:copy(<<"A">>,64),
    S=swarm_direct_path:backoff(Peer,erlang:monotonic_time(millisecond),
        #{id => binary:copy(<<"F">>,64),paths => #{},handles => #{}}),
    try
        ?assertEqual({noreply,S},swarm_direct_path:handle_cast({probe,Peer},S)),
        {noreply,#{paths := #{Peer := #{link := #{agent := Agent}}},backoff := #{Peer := _}}}=
            swarm_direct_path:handle_cast({setup,Peer,#{<<"ufrag">> => <<"theirs">>,<<"pwd">> => <<"secretsecretsecretsecret">>,
                <<"candidates">> => #{},<<"to">> => null}},S),
        unlink(Agent),'Elixir.ExICE.ICEAgent':stop(Agent)
    after
        [ets:delete(T) || T <- Owned],ets:delete(Table),gen_server:stop(Graph)
    end.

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

setup_backoff_test() ->
    {Last,End}=lists:foldl(fun(Window,{S,Now}) ->
        Next=swarm_direct_path:backoff(a,Now,S),
        #{a := {Window,Until,Now}}=maps:get(backoff,Next),
        ?assert(Until-Now>Window div 2 andalso Until-Now=<Window),
        ?assert(swarm_direct_path:cooling(a,Until-1,Next)),
        ?assertNot(swarm_direct_path:cooling(b,Now,Next)),
        ?assertNot(swarm_direct_path:cooling(a,Until,Next)),
        {Next,Until}
    end,{#{},-900000},[2000,4000,8000,16000,32000,60000,60000]),
    ?assertMatch(#{backoff := #{a := {2000,_,_}}},swarm_direct_path:backoff(a,End+600000,Last)),
    Many=lists:foldl(fun(N,S) -> swarm_direct_path:backoff(N,N,S) end,#{},lists:seq(1,300)),
    ?assertEqual(256,map_size(maps:get(backoff,Many))).

flood_stops_before_gossip_test() ->
    with_connected_neighbour(fun(Peer,Agent,#{paths := Paths}=S) ->
        Path=maps:get(Peer,Paths),
        Exhausted=Path#{bucket => {erlang:monotonic_time(millisecond)+100,0}},
        Limited=S#{paths := #{Peer => Exhausted}},
        Event={ex_ice,Agent,{data,<<"packet">>}},
        ?assertEqual({noreply,Limited},swarm_direct_path:handle_info(Event,Limited)),
        ?assertMatch({reply,#{Peer := #{limited := 1,received := 1}},_},
                     swarm_direct_path:handle_call(status,self(),Limited))
    end).
