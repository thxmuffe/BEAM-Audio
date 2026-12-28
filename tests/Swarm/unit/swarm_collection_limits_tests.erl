-module(swarm_collection_limits_tests).
-include_lib("eunit/include/eunit.hrl").

with_server(F) ->
    {ok,S}=swarm_collection_limits:start_link(),
    try F() after gen_server:stop(S) end.
worker(Kind,Parent) ->
    spawn(fun() ->
        R=swarm_collection_limits:run(Kind,fun() -> Parent!{admitted,self()},receive release -> ok end end),
        Parent!{finished,self(),R}
    end).
admitted(P) -> receive {admitted,P} -> ok after 1000 -> error(not_admitted) end.
waiting(N) -> waiting(N,erlang:monotonic_time(millisecond)+1000).
waiting(N,Deadline) ->
    case swarm_collection_limits:status() of
        #{waiting := N} -> ok;
        _ ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true -> receive after 1 -> waiting(N,Deadline) end;
                false -> error(queue_not_ready)
            end
    end.

shared_limit_and_owner_death_test() -> with_server(fun() ->
    Ps=[worker(history,self()) || _ <- lists:seq(1,3)],
    [admitted(P) || P <- Ps],
    Q=worker(history,self()),waiting(1),
    ?assertMatch(#{active := 3,waiting := 1},swarm_collection_limits:status()),
    exit(hd(Ps),kill),admitted(Q),
    ?assertMatch(#{active := 3,waiting := 0},swarm_collection_limits:status()),
    [P!release || P <- tl(Ps)++[Q]]
end).

dead_waiter_is_removed_test() -> with_server(fun() ->
    Ps=[worker(collection,self()) || _ <- lists:seq(1,2)],
    [admitted(P) || P <- Ps],
    Q=worker(collection,self()),waiting(1),exit(Q,kill),waiting(0),
    [P!release || P <- Ps]
end).

bounded_queue_and_explicit_busy_test() -> with_server(fun() ->
    Ps=[worker(history,self()) || _ <- lists:seq(1,3)],
    [admitted(P) || P <- Ps],
    Qs=[worker(history,self()) || _ <- lists:seq(1,12)],waiting(12),
    ?assertEqual({error,busy},swarm_collection_limits:run(history,fun() -> error(should_not_run) end)),
    ?assertMatch(#{rejected := 1},swarm_collection_limits:status()),
    [exit(P,kill) || P <- Ps++Qs]
end).

admission_timeout_and_exception_release_test() -> with_server(fun() ->
    Ps=[worker(history,self()) || _ <- lists:seq(1,3)],
    [admitted(P) || P <- Ps],Q=worker(history,self()),waiting(1),
    #{waiting := [#{ref := Ref}]}=sys:get_state(swarm_collection_limits),
    whereis(swarm_collection_limits)!{admission_timeout,Ref},
    receive {finished,Q,{error,busy}} -> ok after 1000 -> error(no_busy_reply) end,
    [P!release || P <- Ps],
    ?assertError(test_failure,swarm_collection_limits:run(collection,fun() -> error(test_failure) end)),
    %% Release and status calls from this process are ordered at the server.
    ?assertMatch(#{waiting := 0},swarm_collection_limits:status())
end).
