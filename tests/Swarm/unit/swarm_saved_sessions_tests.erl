-module(swarm_saved_sessions_tests).
-include_lib("eunit/include/eunit.hrl").

contacts_test_() ->
    {setup,
     fun() ->
         application:load(ba_device),
         Saved=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
         Dir=filename:join("/tmp","ba_ephemeral_unit_"++integer_to_list(erlang:unique_integer([positive]))),
         os:putenv("BA_STATE_DIR",Dir),
         os:putenv("BA_IDENTITY_SEED","0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
         {ok,Pid}=swarm_saved_sessions:start_link(),unlink(Pid),
         {Pid,Saved,Dir}
     end,
     fun({Pid,Saved,Dir}) ->
         gen_server:stop(Pid,shutdown,5000),
         [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Saved],
         file:del_dir_r(Dir)
     end,
     [fun starts_empty/0,
      fun touch_does_not_create_a_session/0,
      fun a_session_keeps_its_name/0]}.

starts_empty() ->
    ?assertEqual(#{sessions => #{}}, swarm_saved_sessions:list()),
    ?assertMatch(#{fresh := true},swarm_saved_sessions:view(#{})).

%% A Session not remembered is not created by a background update.
touch_does_not_create_a_session() ->
    swarm_saved_sessions:touch(binary:copy(<<"1">>,32),<<"Kitchen">>),
    ?assertEqual(#{sessions => #{}},swarm_saved_sessions:list()).

%% The name is how people tell their Sessions apart, also while they are off.
a_session_keeps_its_name() ->
    Link=swarm_invitation:link(#{<<"authority">> => binary:copy(<<"A">>,64),<<"nonce">> => binary:copy(<<"B">>,32),
                                  <<"secret">> => binary:copy(<<"C">>,32),<<"receptions">> => [<<"wss://example.com/reception">>]}),
    {_,#{<<"session">> := Session}}=swarm_invitation:parse_invitation(Link),
    Name=fun() -> #{sessions := #{Session := E}}=swarm_saved_sessions:list(),maps:get(name,E,undefined) end,
    swarm_saved_sessions:link(Link),
    ?assertEqual(undefined,Name()),
    swarm_saved_sessions:touch(Session,<<"Summer house">>),
    swarm_saved_sessions:touch(Session,undefined),
    swarm_saved_sessions:link(Link),
    ?assertEqual(<<"Summer house">>,Name()),
    %% When somebody was last on air is kept beside it; touching does not set it.
    Entry=fun() -> #{sessions := #{Session := E}}=swarm_saved_sessions:list(),E end,
    ?assertNot(is_map_key(on_air,Entry())),
    swarm_saved_sessions:on_air(Session),
    ?assertMatch(#{on_air := At} when At>0,Entry()),
    #{sessions := Known}=swarm_saved_sessions:list(),
    ?assertEqual(#{sessions => Known,fresh => false},swarm_saved_sessions:view(#{sessions => Known})),
    %% Forgetting the last one does not make the Device new again.
    ?assertMatch(#{fresh := false},swarm_saved_sessions:view(#{sessions => #{},forgotten_sessions => #{Session => true}})).
