-module(swarm_jobs_tests).
-include_lib("eunit/include/eunit.hrl").

devices() -> [integer_to_binary(N) || N <- lists:seq(1,1000)].
shares(Members) -> [swarm_jobs:share(M,Members,{devices(),1000}) || M <- Members].

every_device_falls_to_one_member_test() ->
    Shares=shares([a,b,c,d,e]),
    ?assertEqual(lists:sort(devices()),lists:sort(lists:append(Shares))),
    [?assert(length(S)>120) || S <- Shares].

a_member_leaving_moves_only_its_own_share_test() ->
    [A,B,_]=shares([a,b,c]),
    [A2,B2]=shares([a,b]),
    ?assertEqual([],A--A2),
    ?assertEqual([],B--B2).

a_share_is_bounded_test() ->
    ?assertEqual(50,length(swarm_jobs:share(a,[a,b],{devices(),50}))).
