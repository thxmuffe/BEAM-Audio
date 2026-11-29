-module(ba_trickle_tests).
-include_lib("eunit/include/eunit.hrl").

%% Runs one interval to its end: the action at the send point, and the next interval.
interval(T) ->
    At=ba_trickle:due(T),
    {Action,Sent}=ba_trickle:fire(T,At),
    {quiet,Next}=ba_trickle:fire(Sent,ba_trickle:due(Sent)),
    {Action,At,Next}.

send_point_is_in_the_second_half_of_each_interval_test() ->
    [begin
        T=ba_trickle:new(200,3000,2,1000),
        At=ba_trickle:due(T),
        ?assert(At>=1100 andalso At<1200),
        ?assertEqual({quiet,T},ba_trickle:fire(T,At-1))
     end || _ <- lists:seq(1,50)].

quiet_state_doubles_the_interval_up_to_imax_test() ->
    T0=ba_trickle:new(250,3000,2,0),
    {Lengths,_}=lists:mapfoldl(fun(_,T) ->
        {send,_,Next}=interval(T),
        {maps:get(i,Next),Next}
    end,T0,lists:seq(1,6)),
    ?assertEqual([500,1000,2000,3000,3000,3000],Lengths).

k_consistent_messages_make_a_send_redundant_test() ->
    T=ba_trickle:new(250,3000,2,0),
    {send,_,_}=interval(ba_trickle:heard(T)),
    {quiet,_,Next}=interval(ba_trickle:heard(ba_trickle:heard(T))),
    %% Suppression lasts one interval: the count starts again.
    {send,_,_}=interval(Next).

inconsistency_restarts_from_imin_test() ->
    {send,_,T1}=interval(ba_trickle:new(250,3000,2,0)),
    {send,_,T2}=interval(T1),
    Now=maps:get(start,T2)+10,
    Reset=ba_trickle:reset(T2,Now),
    ?assertEqual(250,maps:get(i,Reset)),
    ?assert(ba_trickle:due(Reset)>=Now+125 andalso ba_trickle:due(Reset)<Now+250),
    %% Already at Imin: nothing to restart.
    Fresh=ba_trickle:new(250,3000,2,0),
    ?assertEqual(Fresh,ba_trickle:reset(Fresh,10)).

a_late_fire_catches_up_test() ->
    T=ba_trickle:new(250,3000,2,0),
    %% The owner was busy for 10 s: one send now, in the current interval.
    {send,Late}=ba_trickle:fire(T,10000),
    {quiet,Caught}=ba_trickle:fire(Late,10000),
    ?assert(ba_trickle:due(Caught)>10000).
