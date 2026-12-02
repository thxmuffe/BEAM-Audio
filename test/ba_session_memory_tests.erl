-module(ba_session_memory_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"0123456789ABCDEF0123456789ABCDEF">>).
id(C) -> list_to_binary(lists:duplicate(64,C)).

%% The memory only grows: Devices are added, never removed; a ban changes the status.
grows_and_keeps_banned_devices_test() -> fixture(fun() ->
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A),id($B)]),sync(),
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A)]),ba_saved_sessions:banned(?S,id($B),true),sync(),
    #{sessions := #{?S := E}}=ba_saved_sessions:list(),
    ?assertEqual(#{id($A) => member,id($B) => banned},maps:get(devices,E)),
    ?assertEqual(<<"IRON2">>,maps:get(name,E)),
    %% Seen again as a member (re-admitted), it is a member again.
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($B)]),sync(),
    ?assertEqual(member,maps:get(id($B),maps:get(devices,maps:get(?S,maps:get(sessions,ba_saved_sessions:list()))))),
    ok=ba_saved_sessions:rename_session(?S,<<"Rooftop">>),
    ?assertEqual(<<"Rooftop">>,maps:get(name,maps:get(?S,maps:get(sessions,ba_saved_sessions:list())))),
    %% It is in the settings, so it survives a restart.
    gen_server:stop(ba_saved_sessions),{ok,_}=ba_saved_sessions:start_link(),
    ?assertEqual(<<"Rooftop">>,maps:get(name,maps:get(?S,maps:get(sessions,ba_saved_sessions:list()))))
end).

sync() -> _=ba_saved_sessions:list(),ok.
fixture(F) ->
    Old=os:getenv("BA_STATE_DIR"),os:unsetenv("BA_STATE_DIR"),
    {ok,_}=ba_settings:start_link(),{ok,_}=ba_saved_sessions:start_link(),
    try F() after
        [try gen_server:stop(P) catch exit:_ -> ok end || P <- [ba_saved_sessions,ba_settings]],
        case Old of false -> ok;_ -> os:putenv("BA_STATE_DIR",Old) end
    end.

%% Forgetting is the person's choice and removes the whole entry.
forget_removes_the_entry_test() -> fixture(fun() ->
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A)]),sync(),
    ok=ba_saved_sessions:forget_session(?S),
    ?assertNot(maps:is_key(?S,maps:get(sessions,ba_saved_sessions:list()))),
    ?assertEqual({error,unknown_session},ba_saved_sessions:forget_session(?S))
end).

forget_survives_background_observation_test() -> fixture(fun() ->
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A)]),sync(),
    ok=ba_saved_sessions:forget_session(?S),
    %% A restored worker or a delayed peer update is not the user's Join.
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A),id($B)]),sync(),
    ?assertNot(maps:is_key(?S,maps:get(sessions,ba_saved_sessions:list()))),
    ?assertNot(maps:is_key(id($B),maps:get(names,ba_saved_sessions:list()))),
    gen_server:stop(ba_saved_sessions),{ok,_}=ba_saved_sessions:start_link(),
    ba_saved_sessions:observe(?S,<<"IRON2">>,[id($A)]),sync(),
    ?assert(ba_saved_sessions:forgotten(?S)),
    ?assertNot(maps:is_key(?S,maps:get(sessions,ba_saved_sessions:list())))
end).

explicit_link_remembers_a_forgotten_session_test() -> fixture(fun() ->
    {Pub,_}=crypto:generate_key(eddsa,ed25519),
    Link=ba_invitation:link(#{<<"authority">> => binary:encode_hex(Pub),
        <<"nonce">> => binary:copy(<<"A">>,32),<<"secret">> => binary:copy(<<"B">>,32),
        <<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    {_,I}=ba_invitation:parse_invitation(Link),Session=maps:get(<<"session">>,I),
    ba_saved_sessions:link(Link),sync(),ok=ba_saved_sessions:forget_session(Session),
    ba_saved_sessions:link(Link),ba_saved_sessions:observe(Session,<<"Revisited">>,[id($A)]),sync(),
    ?assertNot(ba_saved_sessions:forgotten(Session)),
    E=maps:get(Session,maps:get(sessions,ba_saved_sessions:list())),
    ?assertEqual(Link,maps:get(link,E)),
    ?assertEqual(#{id($A) => member},maps:get(devices,E))
end).
