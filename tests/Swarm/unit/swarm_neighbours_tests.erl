-module(swarm_neighbours_tests).
-include_lib("eunit/include/eunit.hrl").

search_diagnostics_distinguish_backoff_from_connected_test() ->
    S=(fixture(<<"A">>))#{target := 4,retry := make_ref()},
    ?assertEqual(connected,swarm_neighbours:discovery_status(S)),
    ?assertMatch(#{phase := backoff,target := 4,accepted := 1},swarm_neighbours:search_status(S)),
    Searching=S#{startup := #{join => <<"search">>,tried => [<<"B">>],requested => #{<<"B">> => true}}},
    ?assertMatch(#{phase := searching,contacts_tried := [<<"B">>],requests_pending := [<<"B">>]},
        swarm_neighbours:search_status(Searching)).

below_target_search_arms_retry_and_restarts_test() ->
    Join= <<"search">>,
    S=(fixture(<<"A">>))#{target := 4,startup := #{join => Join,tried => [],peers => #{},
        ready => [],requested => #{},until => erlang:monotonic_time(millisecond)-1}},
    {noreply,Waiting}=swarm_neighbours:info({search_tick,Join},S),
    ?assertMatch(#{phase := backoff,accepted := 1,target := 4},swarm_neighbours:search_status(Waiting)),
    Ref=maps:get(retry,Waiting),?assert(is_reference(Ref)),
    {noreply,Searching}=swarm_neighbours:info({search_again,Ref},Waiting),
    ?assertMatch(#{phase := searching},swarm_neighbours:search_status(Searching)).

lost_neighbour_starts_repair_without_forgetting_identity_or_rights_test() ->
    Peer=binary:copy(<<"A">>,64),
    S=fixture(Peer),
    {noreply,Next}=swarm_neighbours:info({path_down,Peer},S),
    ?assertEqual(#{},maps:get(active,Next)),
    ?assert(is_map(maps:get(startup,Next))),
    ?assertEqual(maps:get(encountered,S),maps:get(encountered,Next)),
    ?assertEqual(maps:get(held,S),maps:get(held,Next)).

accepted_neighbour_can_restore_without_a_new_search_handshake_test() ->
    Peer=binary:copy(<<"A">>,64),S=fixture(Peer),
    {noreply,Lost}=swarm_neighbours:info({path_down,Peer},S),
    {noreply,Restored}=swarm_neighbours:info({path_restored,Peer},Lost),
    ?assertEqual(#{Peer => true},maps:get(active,Restored)),
    ?assertEqual(done,maps:get(startup,Restored)),
    ?assertEqual(maps:get(encountered,S),maps:get(encountered,Restored)),
    ?assertEqual(maps:get(held,S),maps:get(held,Restored)).

restored_path_does_not_exceed_incoming_capacity_test() ->
    Peer=binary:copy(<<"A">>,64),S=fixture(Peer),
    Full=S#{active := #{<<"B">> => true,<<"C">> => true,<<"D">> => true}},
    ?assertEqual({noreply,Full},swarm_neighbours:info({path_restored,Peer},Full)).

%% State outside an authorized Session isolates discovery transitions from
%% the separate persistence/gossip publication machinery.
fixture(Peer) ->
    (swarm_neighbours:initial())#{id => <<"self">>,session => <<"test">>,state => test,
        primary => <<"unused">>,cap => <<"unused">>,target := 1,startup := done,
        active := #{Peer => true},encountered := [Peer],held => [<<"grant">>,<<"on_air">>]}.

failed_contacts_are_tried_last_and_expire_test() ->
    lists:foreach(fun check_contact_order/1,[-1000,0,1000]).

check_contact_order(Now) ->
    Failed=#{<<"A">> => Now+5,<<"C">> => Now},
    ?assertEqual([<<"B">>,<<"C">>,<<"D">>,<<"A">>],
        swarm_neighbour_policy:queue_order([<<"A">>,<<"B">>,<<"C">>,<<"D">>],Failed,Now)),
    ?assertEqual([<<"A">>,<<"B">>],swarm_neighbour_policy:queue_order([<<"A">>,<<"B">>],#{},Now)).

search_remembers_contacts_that_never_connected_test() ->
    Join= <<"search">>,Gone= <<"G">>,
    S=(fixture(<<"A">>))#{target := 4,startup := #{join => Join,tried => [Gone],peers => #{},
        ready => [],requested => #{},until => erlang:monotonic_time(millisecond)-1}},
    {noreply,Next}=swarm_neighbours:info({search_tick,Join},S),
    #{failed := Failed}=Next,
    ?assert(maps:get(Gone,Failed)>erlang:monotonic_time(millisecond)),
    ?assertNot(is_map_key(<<"A">>,Failed)),
    %% Reception coming back after an outage clears what was learnt.
    {noreply,Back}=swarm_neighbours:info({reception_event,<<"url">>,connected},Next),
    ?assertEqual(#{},maps:get(failed,Back)).

initial_join_spreads_callbacks_test() ->
    #{startup := Initial}=Base=swarm_neighbour_policy:start(join,0,(fixture(a))#{target := 7,active := #{}}),
    Start=Initial#{queue := [a,b,c,d]},
    S=Base#{startup := Start},
    {[{a,2},{b,1},{c,1}],[d]}=swarm_neighbour_policy:initial_groups(0,S),
    ?assertEqual(none,swarm_neighbour_policy:initial_groups(20000,S)),
    Branches=[{a,{alpha,2}},{b,{beta,1}},{c,{gamma,1}}],
    #{startup := #{groups := Groups}=Window}=swarm_neighbour_policy:split({Branches,[d]},0,S),
    #{a := {A,2},b := {B,1},c := {C,1}}=Groups,

    #{startup := Split}=swarm_neighbour_policy:candidate(y,B,900,
        S#{startup := Window#{peers := #{a => true,b => true,c => true,x => A}}}),
    ?assertEqual({undefined,1000,split},maps:get(contact,Split)),
    ?assert(swarm_neighbour_policy:allows_callback(z,C,Split,999)),
    ?assert(swarm_neighbour_policy:allows_callback(z,A,Split,999)),
    ?assertNot(swarm_neighbour_policy:allows_callback(z,B,Split,999)),
    ?assert(swarm_neighbour_policy:allows_callback(y,B,Split,999)),
    ?assertNot(swarm_neighbour_policy:allows_callback(c,A,Split,999)),
    ?assertNot(swarm_neighbour_policy:allows_callback(z,A,Split#{peers := #{x => A,y => A}},999)),
    ?assert(swarm_neighbour_policy:allows_callback(z,B,Split,1000)),
    ?assertNot(swarm_neighbour_policy:allows_callback(z,stale,Split,1000)),
    ?assertEqual(none,swarm_neighbour_policy:initial_groups(0,S#{searched := true})),
    ?assertEqual(none,swarm_neighbour_policy:initial_groups(0,S#{target := 4})),
    ?assertEqual(none,swarm_neighbour_policy:initial_groups(0,S#{startup := Start#{queue := [a,b]}})).

crossed_requests_share_capacity_test() ->
    S=(fixture(<<"A">>))#{startup := #{requested => #{<<"B">> => true},ready => []}},
    ?assert(swarm_neighbour_policy:available(<<"A">>,S)),
    ?assert(swarm_neighbour_policy:available(<<"B">>,S)),
    ?assertNot(swarm_neighbour_policy:available(<<"C">>,S)),
    {Released,offer}=swarm_neighbour_policy:path_down(<<"B">>,S),
    ?assert(swarm_neighbour_policy:available(<<"C">>,Released)).

lost_probe_advances_only_its_search_test() ->
    Peer= <<"B">>,
    Start=#{contact => {Peer,100,collecting},requested => #{},ready => [Peer,<<"C">>]},
    S=(fixture(<<"A">>))#{startup := Start},
    ?assertEqual({S,offer},swarm_neighbour_policy:path_down(<<"other">>,S)),
    ?assertMatch({#{startup := #{contact := undefined,ready := [<<"C">>]}},advance},
                 swarm_neighbour_policy:path_down(Peer,S)).

repair_only_when_below_target_test() ->
    S=(fixture(<<"A">>))#{active := #{<<"A">> => true,<<"B">> => true}},
    {One,offer}=swarm_neighbour_policy:path_down(<<"A">>,S),
    {Empty,search}=swarm_neighbour_policy:path_down(<<"B">>,One),
    ?assertEqual({Empty,offer},swarm_neighbour_policy:path_down(<<"B">>,Empty)).

probe_deadlines_and_reuse_test() ->
    Blocked=fun(P) -> P=:=blocked end,
    Down=fun(_) -> false end,
    S=swarm_neighbour_policy:start(join,0,(fixture(a))#{target := 3,primary := primary,
        receptions := #{other => true,primary => true}}),
    {Looking,{lookup,primary}}=swarm_neighbour_policy:advance(0,Blocked,Down,S),
    ?assertEqual({Looking,wait},swarm_neighbour_policy:advance(1,Blocked,Down,Looking)),
    #{startup := Start}=Looking,
    Listed=swarm_neighbour_policy:contacts([a,blocked,b,b,c],10,Looking#{startup := Start#{lookup := undefined}}),
    {Probing,{probe,b}}=swarm_neighbour_policy:advance(10,Blocked,Down,Listed),
    {Collecting,{introduce,join}}=swarm_neighbour_policy:path_up(b,100,Probing),
    Progress=swarm_neighbour_policy:candidate(d,join,500,Collecting),
    ?assertEqual({Progress,wait},swarm_neighbour_policy:advance(1499,Blocked,Down,Progress)),
    {Next,{probe,c}}=swarm_neighbour_policy:advance(1500,Blocked,Down,Progress),
    {Refresh,{lookup,primary}}=swarm_neighbour_policy:advance(2500,Blocked,Down,Next),
    ?assertEqual({Refresh,wait},swarm_neighbour_policy:advance(3000,Blocked,Down,Refresh)),
    #{startup := Refreshing}=Refresh,
    Complete=Refresh#{startup := Refreshing#{lookup := undefined}},
    %% Already tried b and c. Select the fresh contact before cycling.
    Updated=swarm_neighbour_policy:contacts([b,c,e],3010,Complete),
    {Fresh,{probe,e}}=swarm_neighbour_policy:advance(3010,Blocked,Down,Updated),
    {Again,{probe,b}}=swarm_neighbour_policy:advance(4010,Blocked,Down,Fresh),
    %% Empty or failed refresh still permits the original fallback.
    Empty=swarm_neighbour_policy:contacts([],3010,Complete),
    [?assertMatch({_,{probe,b}},swarm_neighbour_policy:advance(3010,Blocked,Down,Fallback))
        || Fallback <- [Complete,Empty,Next#{receptions := #{}}]],
    ?assertEqual({Refresh,finish},swarm_neighbour_policy:advance(20000,Blocked,Down,Refresh)),
    ?assertEqual({Again,finish},swarm_neighbour_policy:advance(20000,Blocked,Down,Again)).

retry_delay_test() ->
    S=swarm_neighbour_policy:start(join,0,(fixture(a))#{target := 2,retry_ms := 40000}),
    {#{retry_ms := 60000},{retry,40000}}=swarm_neighbour_policy:finish(20000,[],S),
    #{startup := Start}=S,
    Alone=S#{active := #{},startup := Start#{tried := [gone]}},
    ?assertMatch({#{retry_ms := 40000},{retry,0}},swarm_neighbour_policy:finish(20000,[],Alone)),
    ?assertMatch({_,stop},swarm_neighbour_policy:finish(20000,[],S#{target := 1})).

%% ---- The outside link (swarm_outside_link) ---------------------------------------------
outside_link_is_sought_only_with_enough_neighbours_and_room_test() ->
    A=binary:copy(<<"A">>,64),
    Asks=fun(S0) ->
        #{outside := #{timer := Ref}}=S=swarm_outside_link:arm(S0),
        %% Asking keeps the timer's reference for the answer; otherwise it checks later.
        #{outside := #{timer := After}}=swarm_outside_link:look(Ref,S),
        After=:=Ref
    end,
    S=(fixture(A))#{receptions := #{<<"unused">> => true}},
    ?assert(Asks(S)),
    ?assertNot(Asks(S#{receptions := #{}})),
    ?assertNot(Asks(S#{target := 2})),
    ?assertNot(Asks(S#{startup := waiting})),
    ?assertNot(Asks(S#{active := #{A => true,<<"B">> => true}})),
    Have=maps:get(outside,S),
    ?assertNot(Asks(S#{outside := Have#{peer := A}})),
    ?assert(Asks(S#{outside := Have#{peer := <<"lost">>}})).

outside_link_tries_each_new_contact_and_keeps_the_one_that_accepts_test() ->
    [A,B,C]=[binary:copy(P,64) || P <- [<<"A">>,<<"B">>,<<"C">>]],
    #{outside := #{timer := Ref}}=S=swarm_outside_link:arm(fixture(A)),
    First=swarm_outside_link:contacts(Ref,{ok,[A,B,B,C]},S),
    #{outside := #{trying := {B,One,[C]}}}=First,
    ?assertEqual(First,swarm_outside_link:contacts(make_ref(),{ok,[C]},First)),
    ?assertEqual(none,swarm_outside_link:reply(B,<<"other">>,accepted,First)),
    {done,Second}=swarm_outside_link:reply(B,One,full,First),
    #{outside := #{trying := {C,Two,[]}}}=Second,
    ?assertEqual(Second,swarm_outside_link:next(One,Second)),
    {accept,#{outside := Kept}}=swarm_outside_link:reply(C,Two,accepted,Second),
    ?assertMatch(#{peer := C},Kept),?assertNot(is_map_key(trying,Kept)),
    %% A contact that asked us first counts too.
    #{outside := Own}=swarm_outside_link:next(Two,Second#{active := #{A => true,C => true}}),
    ?assertMatch(#{peer := C},Own),
    %% Nobody left: ask less often, until Reception comes back.
    #{outside := #{wait := Later}}=None=swarm_outside_link:next(Two,Second),
    ?assertEqual(2*maps:get(wait,swarm_outside_link:initial()),Later),
    #{outside := Again}=swarm_outside_link:renew(None),
    ?assertMatch(#{peer := undefined,wait := 10000},Again).
