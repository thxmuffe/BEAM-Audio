-module(swarm_read_routes_tests).
-include_lib("eunit/include/eunit.hrl").

first_hop_and_revision_test() ->
    T=swarm_read_routes:new(),
    Key={a,c,<<"request:1">>},
    accepted=swarm_read_routes:accept(T,Key,100,b),
    duplicate=swarm_read_routes:accept(T,Key,100,d),
    duplicate=swarm_read_routes:accept(T,Key,99,d),
    ?assertEqual({ok,b},swarm_read_routes:lookup(T,Key,101)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,{a,e,<<"request:1">>},101)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,{e,c,<<"request:1">>},101)),
    accepted=swarm_read_routes:accept(T,Key,102,d),
    ?assertEqual({ok,d},swarm_read_routes:lookup(T,Key,103)),
    ets:delete(T).

retry_survives_first_attempt_expiry_test() ->
    T=swarm_read_routes:new(),
    First={a,c,<<"request:1">>},Retry={a,c,<<"request:2">>},
    accepted=swarm_read_routes:accept(T,First,100,b),
    accepted=swarm_read_routes:accept(T,Retry,2600,d),
    ?assertEqual({ok,b},swarm_read_routes:lookup(T,First,60099)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,First,60100)),
    ?assertEqual(1,swarm_read_routes:sweep(T,60100)),
    ?assertEqual({ok,d},swarm_read_routes:lookup(T,Retry,60100)),
    ?assertEqual(1,swarm_read_routes:sweep(T,62600)),
    ?assertEqual(0,ets:info(T,size)),
    ets:delete(T).
