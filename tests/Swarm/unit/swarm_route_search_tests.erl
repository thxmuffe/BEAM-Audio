-module(swarm_route_search_tests).
-include_lib("eunit/include/eunit.hrl").

relay_test() ->
    Peers=[a,b,c,d,e,f,g],
    Forward=fun(Id,Depth,S) -> swarm_route_search:forward(key,Id,Depth,a,b,Peers,0,S) end,
    ?assertEqual(#{},Forward(first,4,#{})),
    Start=Forward(first,3,#{}),
    Done=lists:foldl(fun({P,T},S) ->
        {[{key,P,first,4,Ref}],Waiting}=swarm_route_search:due(#{},Peers,T,S),
        ?assertEqual({[],Waiting},swarm_route_search:due(#{},Peers,T+5000,Waiting)),
        swarm_route_search:processed({key,Ref},T,Waiting)
    end,Start,[{c,0},{d,500},{e,1000},{f,1500}]),
    ?assertEqual(Done,Forward(first,0,Done)),
    Next=Forward(second,0,Done),
    ?assertEqual({[],Next},swarm_route_search:due(#{},Peers,1999,Next)),
    ?assertMatch({[{key,c,second,1,_}],_},swarm_route_search:due(#{},Peers,2000,Next)),
    {[],Clean}=swarm_route_search:due(#{},Peers,2000,Done),
    ?assertEqual([],swarm_route_search:deadlines(Clean)),
    ?assertEqual(Clean,Forward(first,0,Clean)).

local_retry_test() ->
    Live=#{key => true},
    S=swarm_route_search:ensure(key,[b],100,#{}),
    {[{key,b,Id,0,Ref}],Waiting}=swarm_route_search:due(Live,[b],100,S),
    ?assertEqual(Waiting,swarm_route_search:forward(key,Id,1,b,a,[c],200,Waiting)),
    ?assertEqual(Waiting,swarm_route_search:processed({key,make_ref()},200,Waiting)),
    Sent=swarm_route_search:processed({key,Ref},300,Waiting),
    ?assertEqual([2300],swarm_route_search:deadlines(Sent)),
    ?assertEqual(Sent,swarm_route_search:ensure(key,[b],2299,Sent)),
    Retry=swarm_route_search:ensure(key,[b],2300,Sent),
    {[{key,b,New,0,_}],_}=swarm_route_search:due(Live,[b],2300,Retry),
    ?assertNotEqual(Id,New),
    {[],Cancelled}=swarm_route_search:due(#{},[b],2300,Retry),
    ?assertEqual([],swarm_route_search:deadlines(Cancelled)).

path_test() ->
    ?assert(swarm_route_search:valid_path(a,c,[a,b,c],d)),
    [?assertNot(swarm_route_search:valid_path(a,c,P,d)) ||
        P <- [[],[a,c,b],[b,c],[a,b,b,c],[a,d,c],[a,1,2,3,4,5,6,7,c]]].
