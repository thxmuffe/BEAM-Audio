-module(ba_join_tests).
-include_lib("eunit/include/eunit.hrl").
-export([crash_child/0]).
crash_child() -> {ok,spawn_link(fun() -> receive crash -> exit({badmatch,<<"PRIVATE_EXCEPTION">>}) end end)}.

session_test_() ->
    {setup,
     fun() ->
         application:load(ba_core),
         Saved=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
         Dir=filename:join("/tmp","ba_ephemeral_unit_"++integer_to_list(erlang:unique_integer([positive]))),
         os:putenv("BA_STATE_DIR",Dir),
         os:putenv("BA_IDENTITY_SEED","0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
         {ok,Pid}=ba_sup:start_link(),unlink(Pid),
         %% The Session workers without a tab's scope, as a unit under test.
         [begin {ok,W}=M:start_link(),unlink(W) end || M <- [ba_reception,ba_join]],
         {Pid,Saved,Dir}
     end,
     fun({Pid,Saved,Dir}) ->
         [try gen_server:stop(M,shutdown,5000) catch exit:_ -> ok end || M <- [ba_join,ba_reception]],
         gen_server:stop(Pid,shutdown,5000),
         [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Saved],
         file:del_dir_r(Dir)
     end,
     [fun idle_and_lifecycle/0,
      fun leave_and_resume_owner/0,
      fun response_time_selection_survives_rejoin_and_ignores_adjustments_when_fixed/0,
      fun kick_everyone_needs_its_own_privilege/0,
      fun kick_is_not_ban/0,
      fun bridge_json_protocol/0,
      fun owner_name_in_connection/0,
      fun crash_notice_does_not_block_supervision/0]}.

owner_name_in_connection() ->
    Original=sys:get_state(ba_join),
    {Pub,Key}=crypto:generate_key(eddsa,ed25519),Id=binary:encode_hex(Pub),Nonce=binary:copy(<<"A">>,32),
    _=Key,Link=ba_invitation:link(#{<<"authority">> => Id,<<"nonce">> => Nonce,
        <<"secret">> => binary:copy(<<"B">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    Saved=#{name => <<"Test">>,config => #{mode => join,invitation => Link}},
    sys:replace_state(ba_join,fun(S) -> S#{remembered := Saved,connection_state := unavailable} end),
    try
        Unknown=ba_join:connection(),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Unknown),<<"Device ",(binary:part(Id,0,12))/binary>>)),
        Name = <<"MacBook Air | A1B2C3D4">>,
        gen_server:cast(ba_join,{peer_name,Id,Name}),
        Known=ba_join:connection(),
        ?assertEqual(Name,maps:get(owner_name,Known)),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Known),Name)),
        ?assertEqual(Name,maps:get(owner_name,ba_device_store:load(session_connection,#{})))
    after sys:replace_state(ba_join,fun(_) -> Original end) end.

response_time_selection_survives_rejoin_and_ignores_adjustments_when_fixed() ->
    ok=ba_join:create(<<"Response time">>,[<<"ws://127.0.0.1:4000/reception">>],undefined),
    {ok,Link}=ba_session_membership:invite(null),
    try
        ?assertMatch({150,true,_,true},ba_session_membership:response_setting()),
        ok=ba_response_time:set(250),
        ok=ba_response_time:set(2000),
        ok=ba_session_membership:adjust_response_time(113),
        ?assertMatch({2000,false,_,true},ba_session_membership:response_setting()),
        ok=ba_join:leave(),
        ok=ba_join:join(Link),
        ?assertMatch({2000,false,_,true},ba_session_membership:response_setting()),
        ?assertMatch(#{offset_ms := 2000,automatic := false},ba_response_time:view()),
        ok=ba_response_time:set(<<"automatic">>),
        ?assertMatch({2000,true,_,true},ba_session_membership:response_setting()),
        ok=ba_session_membership:adjust_response_time(113),
        ?assertMatch({113,true,_,true},ba_session_membership:response_setting())
    after
        ba_join:kick_everyone()
    end.

crash_notice_does_not_block_supervision() ->
    ok=ba_join:create(<<"Crash notice test">>,[<<"ws://127.0.0.1:4000/reception">>],undefined),
    Chat=whereis(ba_chat),
    {ok,Child}=supervisor:start_child(ba_device_sup,
        #{id => ba_crash_test_child,start => {?MODULE,crash_child,[]},restart => temporary}),
    ok=sys:suspend(Chat),
    try
        Ref=monitor(process,Child),Child ! crash,
        receive {'DOWN',Ref,process,Child,_} -> ok after 500 -> error(failure_blocked) end,
        %% The supervisor must finish processing the child exit while chat is
        %% deliberately suspended. Publication cannot be on its restart path.
        _=gen_server:call(ba_device_sup,which_children,500)
    after sys:resume(Chat) end,
    await_notice(100),
    ok=ba_join:kick_everyone(),
    ?assertMatch({error,_},logger:get_handler_config(ba_chat)).
await_notice(0) -> error(no_chat_notice);
await_notice(N) ->
    case ba_chat:history() of
        [#{text := <<"System: ba_join_tests stopped (badmatch).">>}] -> ok;
        _ -> receive after 10 -> ok end,await_notice(N-1)
    end.

idle_and_lifecycle() ->
    ?assertEqual(#{state => idle}, ba_join:status()),
    ?assertEqual({error, no_active_session}, ba_join:kick_everyone()),
    ?assertEqual(ok, ba_join:leave()),
    URL = <<"ws://127.0.0.1:4000/reception">>,
    ?assertEqual(ok, ba_join:create(<<"Living Room Jam">>,[URL],undefined)),
    Status = ba_join:status(),
    ?assertEqual([],[<<"grant">>,<<"kick_everyone">>,<<"on_air">>]--maps:get(privileges,Status)),
    ?assertEqual(<<"Living Room Jam">>, maps:get(name, Status)),
    ?assertEqual(authorized, maps:get(state, Status)),
    ?assertEqual({error, already_in_session}, ba_join:create(<<"Another">>,[URL],undefined)),
    {ok, Link} = ba_session_membership:invite(null),
    ?assert(is_binary(Link)),
    ?assertEqual(ok, ba_join:kick_everyone()),
    ?assertEqual(#{state => idle}, ba_join:status()).

bridge_json_protocol() ->
    %% The bridge takes the page's commands (ba_device_api:client_methods/0) and refuses the rest.
    %% Saved Devices and groups no longer exist; their old commands are refused.
    [begin
        Refused = json:decode(ba_bridge:request(json:encode(#{method => M, request_id => <<"r0">>}))),
        ?assertEqual(<<"Unsupported command.">>, maps:get(<<"error">>, Refused)),
        ?assertEqual(<<"r0">>, maps:get(<<"request_id">>, Refused))
     end || M <- [<<"list_contacts">>,<<"save_contact">>,<<"put_group">>]],
    ListRes = json:decode(ba_bridge:request(json:encode(#{method => <<"snapshot">>}))),
    ?assertEqual(null, maps:get(<<"error">>, ListRes)),
    ?assertEqual([<<"names">>,<<"sessions">>], lists:sort(maps:keys(maps:get(<<"contacts">>, ListRes)))),
    SnapReq = json:encode(#{method => <<"snapshot">>}),
    SnapRes = json:decode(ba_bridge:request(SnapReq)),
    ?assertEqual(<<"session_control">>, maps:get(<<"profile">>, SnapRes)),
    ?assertEqual(#{<<"state">> => <<"idle">>}, maps:get(<<"session">>, SnapRes)).

kick_everyone_needs_its_own_privilege() ->
    ok=ba_join:create(<<"Kick everyone privilege">>,[<<"ws://127.0.0.1:4000/reception">>],undefined),
    Self=maps:get(id,ba_join:status()),Kick=ba_session_privileges:wire(kick_everyone),
    ok=ba_session_membership:take_privilege(Self,Kick),
    ?assertNot(lists:member(<<"kick_everyone">>,maps:get(privileges,ba_join:status()))),
    ?assertEqual({error,kick_everyone_privilege_required},ba_join:kick_everyone()),
    ?assertEqual(authorized,maps:get(state,ba_join:status())),
    %% A grant holder's own request needs nobody else's approval.
    ok=ba_session_membership:request_privilege(Kick),
    ok=ba_join:kick_everyone(),?assertEqual(#{state => idle},ba_join:status()).
%% A kick asks the Device to leave (PLAN 4d); it is not a Ban, and the
%% invitation link still admits it. The kicker stays in the Session.
kick_is_not_ban() ->
    ok=ba_join:create(<<"Kick">>,[<<"ws://127.0.0.1:4000/reception">>],undefined),
    Peer=binary:copy(<<"7">>,64),
    ok=ba_session_membership:grant_privilege(Peer,ba_session_privileges:wire(on_air)),
    ok=ba_session_membership:revoke(Peer),
    ?assertEqual({error,invalid_revocation},ba_session_membership:revoke(maps:get(id,ba_join:status()))),
    ?assertEqual(authorized,maps:get(state,ba_join:status())),
    ok=ba_join:kick_everyone().
leave_and_resume_owner() ->
    ok=ba_join:create(<<"Remember ownership">>,[<<"ws://127.0.0.1:4000/reception">>],undefined),
    Before=ba_join:status(),{ok,Link}=ba_session_membership:invite(null),
    ok=ba_join:leave(),ok=ba_join:leave(),?assertEqual(#{state => idle},ba_join:status()),
    #{config := #{mode := join,invitation := Link}}=ba_device_store:load(session_connection,undefined),
    ok=ba_join:join(Link),After=ba_join:status(),
    ?assertEqual(maps:get(session,Before),maps:get(session,After)),
    ?assertEqual([],[<<"grant">>,<<"kick_everyone">>,<<"on_air">>]--maps:get(privileges,After)),
    ok=ba_join:leave(),#{config := Config}=ba_device_store:load(session_connection,undefined),
    ok=ba_join:start(Config),
    ok=ba_join:kick_everyone(),?assertEqual(undefined,ba_device_store:load(session_connection,undefined)).
