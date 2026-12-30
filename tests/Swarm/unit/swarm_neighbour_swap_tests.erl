%% Four Devices run the exchange over a pretend network: i-o and c-d are
%% neighbours, and i-c and d-o are the closer pairs.
-module(swarm_neighbour_swap_tests).
-include_lib("eunit/include/eunit.hrl").

-define(START,#{i => [o],o => [i],c => [d],d => [c]}).

swaps_both_pairs_test() ->
    W=run(world(),none),
    ?assertEqual(#{i => [c],c => [i],d => [o],o => [d]},maps:get(links,W)),
    ?assertEqual([],maps:get(repairs,W)),
    ?assert(lists:all(fun(S) -> S=:=idle end,maps:values(maps:get(states,W)))).

%% Losing any one message leaves every Device with at least as many links as
%% before. Some may keep one extra.
no_lost_message_costs_a_link_test() ->
    Sent=maps:get(sent,run(world(),none)),
    ?assertEqual(12,Sent),
    [begin
        #{links := Links,states := States}=run(world(),N),
        [?assertMatch([_|_],Ns) || Ns <- maps:values(Links)],
        ?assert(lists:all(fun(S) -> S=:=idle end,maps:values(States)))
     end || N <- lists:seq(1,Sent)].

refusal_changes_nothing_test() ->
    [begin
        W=run((world())#{unfree => [Who]},none),
        ?assertEqual(?START,maps:get(links,W)),
        ?assertEqual([],maps:get(repairs,W))
     end || Who <- [c,d,o]].

protected_or_farther_links_stay_test() ->
    Start=fun(View) -> swarm_neighbour_swap:start(x,o,c,View,0,swarm_neighbour_swap:idle()) end,
    View=view(i,world()),
    ?assertMatch({#{},[{connect,c}]},Start(View)),
    ?assertEqual({idle,[]},Start(View#{protected := [o]})),
    ?assertEqual({idle,[]},Start(View#{distance := fun(_) -> 1 end})),
    ?assertEqual({idle,[]},Start(View#{distance := fun(_) -> unknown end})).

world() -> #{links => ?START,states => maps:map(fun(_,_) -> swarm_neighbour_swap:idle() end,?START),
             repairs => [],sent => 0,unfree => []}.

view(Self,#{links := Links,unfree := Unfree}) ->
    Near=[{i,c},{c,i},{d,o},{o,d}],
    #{self => Self,neighbours => maps:get(Self,Links),target => 1,protected => [],
      free => not lists:member(Self,Unfree),
      distance => fun(P) -> case lists:member({Self,P},Near) of true -> 0;false -> 1 end end}.

%% Deliver, each result before what follows it (a message arrives before its
%% path closes), losing message number Lost, then let reservations lapse.
run(W0,Lost) ->
    {S,Actions}=swarm_neighbour_swap:start(x,o,c,view(i,W0),0,swarm_neighbour_swap:idle()),
    W=deliver([{i,A} || A <- Actions],Lost,put_state(i,S,W0)),
    lists:foldl(fun(P,Acc) ->
        {Next,More}=swarm_neighbour_swap:expire(20000,state(P,Acc)),
        deliver([{P,A} || A <- More],Lost,put_state(P,Next,Acc))
    end,W,[i,c,d,o]).

deliver([],_,W) -> W;
deliver([{From,{connect,To}}|Rest],Lost,W) ->
    {S,Actions}=swarm_neighbour_swap:path(To,up,state(From,W)),
    deliver([{From,A} || A <- Actions]++Rest,Lost,put_state(From,S,W));
deliver([{From,{send,To,Message}}|Rest],Lost,#{sent := N}=W) when N+1=:=Lost ->
    ?assert(is_tuple(Message) andalso From=/=To),
    deliver(Rest,Lost,W#{sent := N+1});
deliver([{From,{send,To,Message}}|Rest],Lost,#{sent := N}=W) ->
    {S,Actions}=swarm_neighbour_swap:message(From,Message,view(To,W),0,state(To,W)),
    deliver([{To,A} || A <- Actions]++Rest,Lost,put_state(To,S,W#{sent := N+1}));
deliver([{From,{use,Peer}}|Rest],Lost,#{links := Links}=W) ->
    deliver(Rest,Lost,W#{links := Links#{From := lists:usort([Peer|maps:get(From,Links)])}});
deliver([{From,{leave,Peer}}|Rest],Lost,#{links := Links}=W) ->
    deliver(Rest,Lost,W#{links := Links#{From := maps:get(From,Links)--[Peer]}});
%% Closing ends the path at both ends. An end that still counted it repairs.
deliver([{From,{close,Peer}}|Rest],Lost,#{links := Links,repairs := Repairs}=W) ->
    Theirs=maps:get(Peer,Links),
    Hurt=case lists:member(From,Theirs) of true -> [Peer|Repairs];false -> Repairs end,
    {S,Actions}=swarm_neighbour_swap:path(From,down,state(Peer,W)),
    Closed=W#{links := Links#{From := maps:get(From,Links)--[Peer],Peer := Theirs--[From]},repairs := Hurt},
    deliver([{Peer,A} || A <- Actions]++Rest,Lost,put_state(Peer,S,Closed)).

state(P,#{states := States}) -> maps:get(P,States).
put_state(P,S,#{states := States}=W) -> W#{states := States#{P := S}}.
