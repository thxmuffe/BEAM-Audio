-module(swarm_trickle_tests).
-include_lib("eunit/include/eunit.hrl").

%% Runs one interval to its end: the action at the send point, and the next interval.
interval(T) ->
    At=swarm_trickle:due(T),
    {Action,Sent}=swarm_trickle:fire(T,At),
    {quiet,Next}=swarm_trickle:fire(Sent,swarm_trickle:due(Sent)),
    {Action,At,Next}.

send_point_is_in_the_second_half_of_each_interval_test() ->
    [begin
        T=swarm_trickle:new(200,3000,2,1000),
        At=swarm_trickle:due(T),
        ?assert(At>=1100 andalso At<1200),
        ?assertEqual({quiet,T},swarm_trickle:fire(T,At-1))
     end || _ <- lists:seq(1,50)].

quiet_state_doubles_the_interval_up_to_imax_test() ->
    T0=swarm_trickle:new(250,3000,2,0),
    {Lengths,_}=lists:mapfoldl(fun(_,T) ->
        {send,_,Next}=interval(T),
        {maps:get(i,Next),Next}
    end,T0,lists:seq(1,6)),
    ?assertEqual([500,1000,2000,3000,3000,3000],Lengths).

k_consistent_messages_make_a_send_redundant_test() ->
    T=swarm_trickle:new(250,3000,2,0),
    {send,_,_}=interval(swarm_trickle:heard(T)),
    {quiet,_,Next}=interval(swarm_trickle:heard(swarm_trickle:heard(T))),
    %% Suppression lasts one interval: the count starts again.
    {send,_,_}=interval(Next).

inconsistency_restarts_from_imin_test() ->
    {send,_,T1}=interval(swarm_trickle:new(250,3000,2,0)),
    {send,_,T2}=interval(T1),
    Now=maps:get(start,T2)+10,
    Reset=swarm_trickle:reset(T2,Now),
    ?assertEqual(250,maps:get(i,Reset)),
    ?assert(swarm_trickle:due(Reset)>=Now+125 andalso swarm_trickle:due(Reset)<Now+250),
    %% Already at Imin: nothing to restart.
    Fresh=swarm_trickle:new(250,3000,2,0),
    ?assertEqual(Fresh,swarm_trickle:reset(Fresh,10)).

a_late_fire_catches_up_test() ->
    T=swarm_trickle:new(250,3000,2,0),
    %% The owner was busy for 10 s: one send now, in the current interval.
    {send,Late}=swarm_trickle:fire(T,10000),
    {quiet,Caught}=swarm_trickle:fire(Late,10000),
    ?assert(swarm_trickle:due(Caught)>10000).
