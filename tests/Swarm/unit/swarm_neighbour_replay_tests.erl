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

%% Both policies receive the same contacts. Preserve the control's failure
%% boundary even when a failed contact would otherwise win the ranking.
compare(Base,Rows,Roles,Failed) ->
    S=?P:start(repair,0,(initial())#{failed := Failed}),
    Peers=[P || #{peer := P} <- Rows],
    #{startup := #{queue := Control}=Start}=Listed=?P:contacts(Peers,1,S),
    {Cooling,Eligible}=lists:partition(fun(P) -> maps:get(P,Failed,1)>1 end,Control),
    ById=maps:from_list([{maps:get(peer,R),R} || R <- Rows]),
    Ranked=swarm_tman:rank(Base,[maps:get(P,ById) || P <- Eligible],Roles)++Cooling,
    ?assertEqual(lists:sort(Control),lists:sort(Ranked)),
    {Listed,Listed#{startup := Start#{queue := Ranked}}}.

queue(#{startup := #{queue := Q}}) -> Q.
nearby(N) -> #{name => nearby,count => N,prefer => [proximity,responsiveness]}.

two_cities_test() ->
    %% Two Devices in one VM, each with its own view of the same peers.
    H= <<"Helsinki">>,T= <<"Tenerife">>,B= <<"Busy">>,
    Rows=[#{peer => B,availability => busy,availability_ms_ago => 1},
          #{peer => T,last_reply_ms => 10},#{peer => H,last_reply_ms => 45}],
    Helsinki=#{H => 1,T => 3,B => 0},Tenerife=#{H => 3,T => 1,B => 0},
    {Control,Local}=compare(Helsinki,Rows,[nearby(1)],#{}),
    {Control,Remote}=compare(Tenerife,Rows,[nearby(1)],#{}),
    ?assertEqual([B,T,H],queue(Control)),
    ?assertEqual([H,T,B],queue(Local)),
    ?assertEqual([T,H,B],queue(Remote)),
    None=links([]),
    ?assertMatch({_,{probe,B}},?P:advance(1,None,None,Control)),
    ?assertMatch({_,{probe,H}},?P:advance(1,None,None,Local)),
    ?assertMatch({_,{probe,T}},?P:advance(1,links([H]),None,Local)),
    ?assertMatch({_,finish},?P:advance(20000,None,None,Local)),
    {Control,Local}=compare(Helsinki,Rows,[nearby(1)],#{}).

application_preferences_test() ->
    Rows=[#{peer => ordinary},#{peer => slow,last_reply_ms => 90},
          #{peer => fast,last_reply_ms => 10,capabilities => [pickup]},
          #{peer => scarce,capacity => 3,reliability => 2}],
    Bands=#{slow => 1,fast => 1,scarce => 0},
    Audio=[nearby(2),#{name => relay,count => 2,prefer => [capacity,reliability]}],
    Warehouse=[nearby(1),#{name => pickup,count => 1,requires => [pickup],
                          prefer => [responsiveness]}],
    {Control,A}=compare(Bands,Rows,Audio,#{}),
    {Control,W}=compare(Bands,Rows,Warehouse,#{}),
    ?assertEqual([scarce,fast,slow,ordinary],queue(A)),
    ?assertEqual([fast,scarce,ordinary,slow],queue(W)),
    {Control,Control}=compare(Bands,Rows,[],#{}),
    {_,Failed}=compare(Bands,Rows,Audio,#{scarce => 100}),
    ?assertEqual([fast,slow,ordinary,scarce],queue(Failed)).

missing_and_tied_evidence_test() ->
    Rows=[#{peer => b},#{peer => a},#{peer => c}],
    {Control,Control}=compare(#{},Rows,[nearby(2)],#{}),
    {Control,Control}=compare(#{a => 1,b => 1},Rows,[nearby(2)],#{}),
    %% A missing position still allows observed responsiveness to help.
    {_,Ranked}=compare(#{},Rows++[#{peer => d,last_reply_ms => 40}],[nearby(2)],#{}),
    ?assertEqual([d,b,a,c],queue(Ranked)).

audio_seven_places_test() ->
    Rows=[#{peer => far},#{peer => r1,capacity => 2,reliability => 1},
          #{peer => r2,capacity => 2,reliability => 3}] ++
         [#{peer => N} || N <- lists:seq(1,5)],
    Bands=#{far => 3,1 => 1,2 => 1,3 => 1,4 => 1,5 => 1},
    Audio=[nearby(5),#{name => relay,count => 2,prefer => [capacity,reliability]}],
    {Control,Ranked}=compare(Bands,Rows,Audio,#{}),
    ?assertEqual([far,r1,r2,1,2,3,4],lists:sublist(queue(Control),7)),
    ?assertEqual([r2,r1,1,2,3,4,5],lists:sublist(queue(Ranked),7)).

%% Formation replay: keep Reception's order without evidence. With local
%% observations, rank before splitting the initial seven places across roots.
formation_replay_test() ->
    Peers=[a,b,c,d,e],
    Search=?P:start(join,0,(initial())#{target := 7}),
    #{startup := Start}=Control=?P:contacts(Peers,1,Search),
    Rows=[#{peer => P} || P <- queue(Control)],
    Roots=fun(Bands) ->
        Order=swarm_tman:rank(Bands,Rows,[nearby(3)]),
        ?P:initial_groups(1,Control#{startup := Start#{queue := Order}})
    end,
    ?assertEqual(?P:initial_groups(1,Control),Roots(#{})),
    ?assertEqual({[{e,2},{d,1},{c,1}],[a,b]},Roots(#{a=>5,b=>4,c=>3,d=>2,e=>1})).

%% Full view: only compare replaceable places. No admission or eviction.
%% Existing contacts come first so ties favour keeping the working link.
optimisation_replay_test() ->
    Current=[outside,playing,a,b],
    Eligible=Current--[outside,playing],
    Rows=[#{peer => P} || P <- Eligible++[c]],
    Suggest=fun(Bands) ->
        Ranked=swarm_tman:rank(Bands,Rows,[nearby(2)]),
        lists:sublist(Ranked,length(Eligible))--Eligible
    end,
    ?assertEqual([],Suggest(#{})),
    ?assertEqual([],Suggest(#{a=>1,b=>2,c=>2})),
    ?assertEqual([c],Suggest(#{a=>1,b=>3,c=>2})).
