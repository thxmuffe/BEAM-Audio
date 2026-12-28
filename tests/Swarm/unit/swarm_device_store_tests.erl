-module(swarm_device_store_tests).
-include_lib("eunit/include/eunit.hrl").

records_in_another_format_are_dropped_identity_is_retained_test() ->
    Dir = filename:join("/tmp","ba_device-state-reset-"++integer_to_list(erlang:unique_integer([positive]))),
    Saved = [{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Names = [policy,authority,reception,audio_subscription],
    try
        os:putenv("BA_STATE_DIR",Dir),
        os:putenv("BA_IDENTITY_SEED",binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(32)))),
        Identity = swarm_authentication:identity(),
        ok = filelib:ensure_dir(filename:join(Dir,"state")),
        [begin
            Path = filename:join(Dir,atom_to_list(Name)++".term"),
            ok = file:write_file(Path,term_to_binary(#{version => 1,data => old_relationship})),
            ?assertEqual(undefined,swarm_device_store:load(Name,undefined)),
            ok = swarm_device_store:save(Name,fresh_relationship),
            ?assertEqual(fresh_relationship,swarm_device_store:load(Name,undefined))
        end || Name <- Names],
        ?assertEqual(Identity,swarm_authentication:identity()),
        ok = file:write_file(filename:join(Dir,"policy.term"),term_to_binary(#{version => 99,data => invalid})),
        ?assertEqual(undefined,swarm_device_store:load(policy,undefined))
    after
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K,V) end || {K,V} <- Saved],
        [file:delete(filename:join(Dir,atom_to_list(N)++".term")) || N <- Names],
        file:del_dir(Dir)
    end.

forget_discards_return_and_privileges_test() ->
    Dir=filename:join("/tmp","ba-forget-state-"++integer_to_list(erlang:unique_integer([positive]))),
    Saved=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Session=binary:copy(<<"A">>,32),Other=binary:copy(<<"B">>,32),
    try
        os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$1)),
        [swarm_session_scope:run(Scope,fun() ->
            ok=swarm_device_store:save(held_privileges,#{Session => #{signed => old_privileges},Other => #{signed => keep_privileges}}),
            ok=swarm_device_store:save(session_connection,#{session => Session,config => #{invitation => <<"forgotten link">>}})
        end) || Scope <- [Session]],
        ok=swarm_sessions:forget(Session),
        [swarm_session_scope:run(Scope,fun() ->
            ?assertEqual(#{Other => #{signed => keep_privileges}},swarm_device_store:load(held_privileges,#{})),
            ?assertEqual(undefined,swarm_device_store:load(session_connection,undefined))
        end) || Scope <- [Session]]
    after
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Saved],
        file:del_dir_r(Dir)
    end.
