%% Only the policy and EUnit are needed. Time, IDs and live links are inputs.
-module(swarm_neighbour_replay_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P,swarm_neighbour_policy).

initial() ->
    (?P:initial(1))#{primary => <<"desk">>,receptions := #{<<"desk">> => true},held => [<<"grant">>]}.

links(Peers) -> fun(Peer) -> lists:member(Peer,Peers) end.

%% Replay the same lookup, probe and outgoing request for an initial join
%% and for repair. The link works before the peer answers the request.
request(Join,Peer,At,S) ->
    None=links([]),Up=links([Peer]),
    Searching=?P:start(Join,At,S),
    {Looking,{lookup,<<"desk">>}}=?P:advance(At,None,None,Searching),
    #{startup := Start}=Looking,
    Listed=?P:contacts([Peer],At+1,Looking#{startup := Start#{lookup := undefined}}),
    {Probing,{probe,Peer}}=?P:advance(At+1,None,None,Listed),
    {Candidate,{introduce,Join}}=?P:path_up(Peer,At+2,Probing),
    {Pending,[Peer]}=?P:offer(At+2,Up,?P:ready(Peer,Candidate)),
    ?assertEqual([],?P:present(Up,Pending)),
    Pending.

joined(B,First) ->
    Pending=request(First,B,0,initial()),
    {Joined,{activate,finish}}=?P:reply(B,First,accepted,3,links([B]),Pending),
    {Stable,stop}=?P:finish(3,[B],Joined),
    Stable.

join_departure_replacement_test() ->
    B= <<"B">>,C= <<"C">>,First= <<"first">>,Repair= <<"repair">>,
    Stable=joined(B,First),
    ?assertEqual([B],?P:present(links([B]),Stable)),
    ?assertEqual([],?P:present(links([]),Stable)),
    %% Departure closes the link. A second down event cannot start a second search.
    {Lost,search}=?P:path_down(B,Stable),
    ?assertEqual({Lost,offer},?P:path_down(B,Lost)),
    Waiting=request(Repair,C,10,Lost),
    ?assertEqual({Waiting,wait},?P:reply(B,First,accepted,13,links([B,C]),Waiting)),
    {Recovered,{activate,finish}}=?P:reply(C,Repair,accepted,14,links([C]),Waiting),
    {Done,stop}=?P:finish(14,[C],Recovered),
    ?assertEqual([C],?P:present(links([B,C]),Done)),
    ?assertEqual(maps:get(held,Stable),maps:get(held,Done)).

late_reply_after_retry_test() ->
    B= <<"B">>,Up=links([B]),
    Pending=request(<<"old">>,B,0,initial()),
    {Expired,offer}=?P:reply(B,<<"old">>,accepted,20000,Up,Pending),
    {Alone,{retry,0}}=?P:finish(20000,[B],Expired),
    Again=request(<<"new">>,B,20001,Alone),
    %% Same peer and a live path, but the reply belongs to the old search.
    ?assertEqual({Again,wait},?P:reply(B,<<"old">>,accepted,20004,Up,Again)),
    {Disconnected,offer}=?P:reply(B,<<"new">>,accepted,20005,links([]),Again),
    ?assertEqual([],?P:present(Up,Disconnected)),
    ?assertEqual({Disconnected,wait},?P:reply(B,<<"new">>,accepted,20006,Up,Disconnected)).

restoration_during_repair_test() ->
    B= <<"B">>,C= <<"C">>,
    {Lost,search}=?P:path_down(B,joined(B,<<"first">>)),
    Waiting=request(<<"repair">>,C,10,Lost),
    %% Only a previously admitted path gets a restoration event. Its return
    %% fills the target before the replacement's answer arrives.
    ?assert(?P:available(B,Waiting)),
    {Back,{activate,finish}}=?P:admit(B,13,Waiting),
    {Done,stop}=?P:finish(13,[C],Back),
    ?assertEqual({Done,wait},?P:reply(C,<<"repair">>,accepted,14,links([B,C]),Done)),
    ?assertEqual([B],?P:present(links([B,C]),Done)).

full_contact_refresh_test() ->
    B= <<"B">>,C= <<"C">>,Up=links([B,C]),None=links([]),
    Pending=request(first,B,0,initial()),
    {Full,offer}=?P:reply(B,first,full,3,Up,Pending),
    {Refreshing,{lookup,<<"desk">>}}=?P:advance(1002,None,Up,Full),
    #{startup := #{join := first,until := 20000}=Start}=Refreshing,
    Listed=?P:contacts([B,C],1003,Refreshing#{startup := Start#{lookup := undefined}}),
    {Probe,{probe,C}}=?P:advance(1003,None,Up,Listed),
    {Candidate,{introduce,first}}=?P:path_up(C,1004,Probe),
    {Asked,[C]}=?P:offer(1004,Up,?P:ready(C,Candidate)),
    {Joined,{activate,finish}}=?P:reply(C,first,accepted,1005,Up,Asked),
    ?assertEqual([C],?P:present(Up,Joined)).
