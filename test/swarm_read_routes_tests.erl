-module(swarm_read_routes_tests).
-include_lib("eunit/include/eunit.hrl").

first_hop_and_revision_test() ->
    Key={a,c,<<"request:1">>},
    Until=erlang:system_time(millisecond)+60000,
    {accepted,T}=swarm_read_routes:accept(undefined,Key,Until,<<"b">>,<<"1">>),
    duplicate=swarm_read_routes:accept(T,Key,Until,<<"d">>,<<"1">>),
    duplicate=swarm_read_routes:accept(T,Key,Until-1,<<"d">>,<<"1">>),
    ?assertEqual({ok,<<"b">>},swarm_read_routes:lookup(T,Key,Until-1)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,{a,e,<<"request:1">>},Until-1)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,{e,c,<<"request:1">>},Until-1)),
    {accepted,T}=swarm_read_routes:accept(T,Key,Until+2,<<"d">>,<<"1">>),
    ?assertEqual({ok,<<"d">>},swarm_read_routes:lookup(T,Key,Until)),
    swarm_read_routes:close(T).

retry_survives_first_attempt_expiry_test() ->
    First={a,c,<<"request:1">>},Retry={a,c,<<"request:2">>},
    Now=erlang:system_time(millisecond),
    {accepted,T}=swarm_read_routes:accept(undefined,First,Now,<<"b">>,<<"1">>),
    {accepted,T}=swarm_read_routes:accept(T,Retry,Now+2500,<<"d">>,<<"2">>),
    ?assertEqual({ok,<<"b">>},swarm_read_routes:lookup(T,First,Now-1)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,First,Now)),
    {Table,Ref}=T,
    {Table,NextRef}=Next=on_timer(T,Now),
    ?assertNotEqual(NextRef,Ref),
    ?assertEqual(1,ets:info(Table,size)),
    ?assertEqual({ok,<<"d">>},swarm_read_routes:lookup(Next,Retry,Now)),
    swarm_read_routes:close(Next).

idle_then_restart_test() ->
    Now=erlang:system_time(millisecond),
    Key={a,c,<<"request:1">>},
    {accepted,{Table,Ref}=First}=swarm_read_routes:accept(undefined,Key,Now,<<"b">>,<<"1">>),
    undefined=Idle=on_timer(First,Now),
    ?assertEqual(undefined,ets:info(Table)),
    {accepted,{NewTable,NewRef}=Second}=swarm_read_routes:accept(Idle,Key,Now,<<"d">>,<<"1">>),
    ?assertNotEqual(Ref,NewRef),
    ?assertEqual(Second,swarm_read_routes:expire(Second,Ref,Now)),
    undefined=on_timer(Second,Now),
    ?assertEqual(undefined,ets:info(NewTable)).

on_timer({_,Ref}=Routes,Now) ->
    receive {timeout,Ref,expire_read_routes} -> swarm_read_routes:expire(Routes,Ref,Now)
    after 1000 -> error(missing_cleanup_timer) end.

legacy_alias_is_scoped_and_expires_test() ->
    Now=erlang:system_time(millisecond),
    Key={a,c,<<"request:old">>},Alias={a,c,<<"request:1">>},
    {accepted,T}=swarm_read_routes:accept(undefined,Key,Now,<<"b">>,<<"1">>),
    ?assertEqual(legacy,swarm_read_routes:lookup(T,Alias,Now-1)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,{e,c,<<"request:1">>},Now-1)),
    ?assertEqual(missing,swarm_read_routes:lookup(T,Alias,Now)),
    undefined=Idle=on_timer(T,Now),
    ?assertEqual(missing,swarm_read_routes:lookup(Idle,Alias,Now)).
