-module(swarm_session_memory_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"0123456789ABCDEF0123456789ABCDEF">>).

sync() -> _=swarm_saved_sessions:list(),ok.
fixture(F) ->
    Old=os:getenv("BA_STATE_DIR"),os:unsetenv("BA_STATE_DIR"),
    {ok,Graph}=swarm_local_graph:start_link(),
    {ok,_}=swarm_settings:start_link(),{ok,_}=swarm_saved_sessions:start_link(),
    try F() after
        unlink(Graph),exit(Graph,shutdown),
        [try gen_server:stop(P) catch exit:_ -> ok end || P <- [swarm_saved_sessions,swarm_settings]],
        case Old of false -> ok;_ -> os:putenv("BA_STATE_DIR",Old) end
    end.

%% Forgetting is the person's choice and removes the whole entry.
forget_removes_the_entry_test() -> fixture(fun() ->
    swarm_saved_sessions:link(invite()),sync(),
    ok=swarm_saved_sessions:forget_session(session()),
    ?assertNot(maps:is_key(session(),maps:get(sessions,swarm_saved_sessions:list()))),
    ?assertEqual({error,unknown_session},swarm_saved_sessions:forget_session(session()))
end).

%% Settings written when Devices were saved lose them; the Session's name, link and last remain.
old_devices_are_dropped_test() -> fixture(fun() ->
    Session=session(),
    ok=swarm_settings:put(saved_sessions,#{sessions => #{Session => #{link => null,last => 0,devices => #{<<"x">> => member},name => <<"Old">>}},
                                        names => #{<<"x">> => <<"Old">>}}),
    gen_server:stop(swarm_saved_sessions),{ok,_}=swarm_saved_sessions:start_link(),
    ?assertEqual(#{sessions => #{Session => #{link => null,last => 0,name => <<"Old">>}}},swarm_saved_sessions:list()),
    swarm_saved_sessions:touch(Session,<<"New">>),sync(),
    #{sessions := #{Session := #{last := Last,name := <<"New">>}}}=swarm_saved_sessions:list(),
    ?assert(Last>0)
end).

%% A restored worker's update is not the person's Join: it never recreates the entry.
forget_survives_background_update_test() -> fixture(fun() ->
    swarm_saved_sessions:link(invite()),sync(),
    ok=swarm_saved_sessions:forget_session(session()),
    swarm_saved_sessions:touch(session(),<<"New">>),sync(),
    ?assertNot(maps:is_key(session(),maps:get(sessions,swarm_saved_sessions:list()))),
    gen_server:stop(swarm_saved_sessions),{ok,_}=swarm_saved_sessions:start_link(),
    swarm_saved_sessions:touch(session(),<<"New">>),sync(),
    ?assert(swarm_saved_sessions:forgotten(session())),
    ?assertNot(maps:is_key(session(),maps:get(sessions,swarm_saved_sessions:list())))
end).

explicit_link_remembers_a_forgotten_session_test() -> fixture(fun() ->
    Link=invite(),Session=session(),
    swarm_saved_sessions:link(Link),sync(),ok=swarm_saved_sessions:forget_session(Session),
    swarm_saved_sessions:link(Link),sync(),
    ?assertNot(swarm_saved_sessions:forgotten(Session)),
    ?assertEqual(Link,maps:get(link,maps:get(Session,maps:get(sessions,swarm_saved_sessions:list()))))
end).

%% A fixed invitation; its Session is session().
invite() ->
    {Pub,_}=crypto:generate_key(eddsa,ed25519,binary:copy(<<1>>,32)),
    swarm_invitation:link(#{<<"authority">> => binary:encode_hex(Pub),
        <<"nonce">> => binary:copy(<<"A">>,32),<<"secret">> => binary:copy(<<"B">>,32),
        <<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}).
session() -> {_,I}=swarm_invitation:parse_invitation(invite()),maps:get(<<"session">>,I).
