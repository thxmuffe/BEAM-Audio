-module(ba_session_view_tests).
-include_lib("eunit/include/eunit.hrl").
%% The active view (ba_session:select/5; PLAN 4c step 4).

ids(N) -> [list_to_binary(io_lib:format("~64.16.0B",[I])) || I <- lists:seq(1,N)].

%% Up to eight neighbours: in a small Session every known Device is one.
a_small_session_has_everyone_as_neighbour_test() ->
    Known=ids(5),
    {Active,_}=ba_session:select(#{},Known,fun(_) -> false end,#{},1000),
    ?assertEqual(Known,lists:sort(maps:keys(Active))).

%% A larger one keeps eight, and keeps them while they live.
a_large_session_keeps_eight_while_they_live_test() ->
    Known=ids(40),
    {Active,_}=ba_session:select(#{},Known,fun(_) -> true end,#{},1000),
    ?assertEqual(8,map_size(Active)),
    {Same,_}=ba_session:select(Active,Known,fun(_) -> true end,#{},500000),
    ?assertEqual(Active,Same).

%% A neighbour not heard and without a path is lost after its grace, replaced
%% from the known, and not taken back while it cools down unless heard again.
a_lost_neighbour_is_replaced_and_cools_down_test() ->
    [Gone|Rest]=Known=ids(9),
    Active0=maps:from_list([{P,0} || P <- lists:sublist(Known,8)]),
    Alive=fun(P) -> P=/=Gone end,
    {Graced,_}=ba_session:select(Active0,Known,Alive,#{},10000),
    ?assert(maps:is_key(Gone,Graced)),
    {Active,Dropped}=ba_session:select(Active0,Known,Alive,#{},40000),
    ?assertNot(maps:is_key(Gone,Active)),
    ?assertEqual(lists:sort(Rest),lists:sort(maps:keys(Active))),
    ?assert(maps:is_key(Gone,Dropped)),
    %% Room again, but Gone still cools down...
    {Later,_}=ba_session:select(maps:remove(hd(Rest),Active),Known--[hd(Rest)],Alive,Dropped,50000),
    ?assertNot(maps:is_key(Gone,Later)),
    %% ...unless it is heard again.
    {Back,_}=ba_session:select(maps:remove(hd(Rest),Active),Known--[hd(Rest)],fun(_) -> true end,Dropped,50000),
    ?assert(maps:is_key(Gone,Back)).
