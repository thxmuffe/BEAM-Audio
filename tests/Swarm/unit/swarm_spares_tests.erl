-module(swarm_spares_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P,swarm_neighbour_policy).

id(N) -> binary:encode_hex(<<N:256>>).
none(_) -> false.

state() ->
    (?P:initial(1))#{id => id(0),active := #{id(1) => true},startup := done,
                     searched := true,primary => desk,receptions := #{desk => true}}.

repair(S) ->
    {Lost,search}=?P:path_down(id(1),S),
    swarm_spares:prepare(0,?P:start(repair,0,Lost)).

control_and_replacement_test() ->
    Control=repair(state()),
    ?assertMatch({_,{lookup,desk}},?P:advance(0,fun none/1,fun none/1,Control)),
    P=id(2),
    Learned=swarm_spares:learn([P],-1,fun none/1,(state())#{spares => []}),
    ?assertEqual(maps:get(active,state()),maps:get(active,Learned)),
    {Probe,{probe,P}}=?P:advance(0,fun none/1,fun none/1,repair(Learned)),
    {Up,{introduce,repair}}=?P:path_up(P,1,swarm_spares:remove(P,Probe)),
    Live=fun(X) -> X=:=P end,
    {Asked,[P]}=?P:offer(1,Live,?P:ready(P,Up)),
    ?assertEqual([],?P:present(Live,Asked)),
    {Joined,{activate,finish}}=?P:reply(P,repair,accepted,2,Live,Asked),
    ?assertEqual([P],?P:present(Live,Joined)),
    ?assertMatch(#{spares := [],startup := #{lookups := 0}},Joined).

bounded_fallback_test() ->
    S=swarm_spares:learn([id(N) || N <- [2,3,4]],-5,fun none/1,(state())#{spares => []}),
    {First,{probe,A}}=?P:advance(0,fun none/1,fun none/1,repair(S)),
    {Second,{probe,B}}=?P:advance(1000,fun none/1,fun none/1,First),
    ?assertNotEqual(A,B),
    {Lookup,{lookup,desk}}=?P:advance(2000,fun none/1,fun none/1,Second),
    ?assertMatch(#{startup := #{until := 20000,join := repair}},Lookup),
    ?assertMatch({_,{lookup,desk}},?P:advance(0,fun(_) -> true end,fun none/1,repair(S))).

filter_and_expiry_test() ->
    Empty=(state())#{spares => []},
    S=swarm_spares:learn([id(N) || N <- [0,1,2,3,4]],-120000,fun(P) -> P=:=id(2) end,Empty),
    ?assertEqual([{id(3),0},{id(4),0}],maps:get(spares,S)),
    ?assertMatch(#{spares := [],startup := #{queue := []}},repair(S)),
    More=lists:foldl(fun(N,Acc) -> swarm_spares:learn([id(N)],-1,fun none/1,Acc) end,S,lists:seq(3,50)),
    ?assertEqual(30,length(maps:get(spares,More))),
    ?assertEqual(2,length(maps:get(queue,maps:get(startup,repair(More))))),
    ?assertEqual([],maps:get(spares,repair(Empty#{spares := [{id(3),1}],failed := #{id(3) => 5}}))).

sample_test() ->
    Ids=[id(N) || N <- lists:seq(1,10)],
    {Active,Spare}=lists:split(5,Ids),
    Sample=swarm_spares:sample(Active,Spare),
    ?assertEqual(3,length(Sample--Spare)),
    ?assertEqual(2,length(Sample--Active)),
    ?assertEqual(ok,swarm_spares:valid(Sample)),
    [?assertException(error,_,swarm_spares:valid(Bad)) || Bad <- [[],Ids,[id(1),id(1)],[<<"bad">>]]].
