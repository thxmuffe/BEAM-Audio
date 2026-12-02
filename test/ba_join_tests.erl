-module(ba_join_tests).
-include_lib("eunit/include/eunit.hrl").
-export([crash_child/0]).
crash_child() -> {ok,spawn_link(fun() -> receive crash -> exit({badmatch,<<"PRIVATE_EXCEPTION">>}) end end)}.

device_startup_restores_participation_test() ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED","BA_PLATFORM"]],
    Dir=filename:join(os:getenv("TMPDIR",os:getenv("TEMP","/tmp")),
                      "ba-startup-"++integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("BA_STATE_DIR",Dir),
    os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$C)),
    os:unsetenv("BA_PLATFORM"),
    try
        FirstUrl= <<"ws://127.0.0.1:4000/reception">>,SecondUrl= <<"ws://127.0.0.1:4001/reception">>,
        Link=ba_invitation:link(#{<<"authority">> => binary:copy(<<"A">>,64),<<"nonce">> => binary:copy(<<"B">>,32),
                                  <<"secret">> => binary:copy(<<"C">>,32),<<"receptions">> => [FirstUrl,SecondUrl]}),
        Command=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link,<<"reception">> => SecondUrl},
        {ok,#{<<"error">> := null,device := Device,session_id := Id,session := #{state := authorized,session := Id}}}=
            beamaudio:start(#{session => Command,consent => #{speaker => true}}),
        ?assertMatch(#{primary := SecondUrl},
            ba_session_scope:run(Id,fun() -> ba_device_store:load(receptions,undefined) end)),
        ok=ba_settings:flush(),
        ok=application:stop(ba_device),
        {ok,_}=beamaudio:start(),
        ?assertMatch(#{session_id := Id,session := #{state := authorized,session := Id}},
            ba_sessions:request(#{<<"method">> => <<"snapshot">>})),
        ?assert(maps:get(speaker,ba_device_config:consent())),
        CleanDir=filename:join(Dir,"clean"),
        ?assertEqual({error,device_already_started},beamaudio:start_clean(CleanDir)),
        ok=application:stop(ba_device),
        ?assertEqual({error,eexist},beamaudio:start_clean(Dir)),
        {ok,_}=beamaudio:start_clean(CleanDir),
        #{device := CleanDevice,session := #{state := idle}}=
            ba_sessions:request(#{<<"method">> => <<"snapshot">>}),
        ?assertNotEqual(Device,CleanDevice),
        ?assertNot(maps:get(speaker,ba_device_config:consent())),
        ?assert(filelib:is_regular(filename:join(Dir,"settings.config")))
    after
        application:stop(ba_device),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        file:del_dir_r(Dir)
    end.

session_test_() ->
    {setup,
     fun() ->
         application:load(ba_device),
         Saved=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
         Dir=filename:join("/tmp","ba_ephemeral_unit_"++integer_to_list(erlang:unique_integer([positive]))),
         os:putenv("BA_STATE_DIR",Dir),
         os:putenv("BA_IDENTITY_SEED","0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
         %% The Device as it starts: its one empty Session tab runs ba_join.
         {ok,Pid}=ba_device_sup:start_link(),unlink(Pid),
         #{session_id := Id}=ba_sessions:request(#{<<"method">> => <<"snapshot">>}),
         {Pid,Saved,Dir,Id}
     end,
     fun({Pid,Saved,Dir,_}) ->
         gen_server:stop(Pid,shutdown,5000),
         [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Saved],
         file:del_dir_r(Dir)
     end,
     fun(_) -> [fun() -> in_first_tab(),F() end || F <- [
      fun idle_and_lifecycle/0,
      fun leave_and_resume_owner/0,
      fun response_time_selection_survives_rejoin_and_ignores_adjustments_when_fixed/0,
      fun kick_everyone_needs_its_own_privilege/0,
      fun kick_is_not_ban/0,
      fun bridge_json_protocol/0,
      fun owner_name_in_connection/0,
      fun crash_notice_does_not_block_supervision/0]] end}.

%% Commands run in the Device's first Session tab, as the app's do.
in_first_tab() ->
    #{session_id := Id}=ba_sessions:request(#{<<"method">> => <<"snapshot">>}),
    put(ba_session_scope,Id),ok.
%% Create as the app does: ba_sessions moves the empty tab to the created
%% Session's own ID (it names this Device as creator); later calls run there.
create(Name) ->
    #{<<"error">> := null,session_id := Id}=ba_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => Name,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    put(ba_session_scope,Id),ok.

owner_name_in_connection() ->
    Join=ba_session_scope:ref(ba_join),Original=sys:get_state(Join),
    {Pub,Key}=crypto:generate_key(eddsa,ed25519),Id=binary:encode_hex(Pub),Nonce=binary:copy(<<"A">>,32),
    _=Key,Link=ba_invitation:link(#{<<"authority">> => Id,<<"nonce">> => Nonce,
        <<"secret">> => binary:copy(<<"B">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    Saved=#{name => <<"Test">>,config => #{mode => join,invitation => Link}},
    sys:replace_state(Join,fun(S) -> S#{remembered := Saved,connection_state := unavailable} end),
    try
        Unknown=ba_join:connection(),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Unknown),<<"Device ",(binary:part(Id,0,12))/binary>>)),
        Name = <<"MacBook Air | A1B2C3D4">>,
        gen_server:cast(Join,{peer_name,Id,Name}),
        Known=ba_join:connection(),
        ?assertEqual(Name,maps:get(owner_name,Known)),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Known),Name)),
        ?assertEqual(Name,maps:get(owner_name,ba_device_store:load(session_connection,#{})))
    after sys:replace_state(Join,fun(_) -> Original end) end.

response_time_selection_survives_rejoin_and_ignores_adjustments_when_fixed() ->
    ok=create(<<"Response time">>),
    {ok,Link}=ba_session:invite(null),
    try
        ?assertMatch({150,true,_,true},ba_session_records:response_setting()),
        ok=ba_response_time:set(250),
        ok=ba_response_time:set(2000),
        ok=ba_session_records:adjust_response_time(113),
        ?assertMatch({2000,false,_,true},ba_session_records:response_setting()),
        ok=ba_join:leave(),
        ok=ba_join:join(Link),
        ?assertMatch({2000,false,_,true},ba_session_records:response_setting()),
        ?assertMatch(#{offset_ms := 2000,automatic := false},ba_response_time:view()),
        ok=ba_response_time:set(<<"automatic">>),
        ?assertMatch({2000,true,_,true},ba_session_records:response_setting()),
        ok=ba_session_records:adjust_response_time(113),
        ?assertMatch({113,true,_,true},ba_session_records:response_setting())
    after
        ba_join:kick_everyone()
    end.

crash_notice_does_not_block_supervision() ->
    ok=create(<<"Crash notice test">>),
    Chat=ba_session_scope:whereis(ba_chat),Sup=ba_session_scope:ref(ba_session_device_sup),
    {ok,Child}=supervisor:start_child(Sup,
        #{id => ba_crash_test_child,start => {?MODULE,crash_child,[]},restart => temporary}),
    ok=sys:suspend(Chat),
    try
        Ref=monitor(process,Child),Child ! crash,
        receive {'DOWN',Ref,process,Child,_} -> ok after 500 -> error(failure_blocked) end,
        %% The supervisor must finish processing the child exit while chat is
        %% deliberately suspended. Publication cannot be on its restart path.
        _=gen_server:call(Sup,which_children,500)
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
    ?assertEqual(ok, create(<<"Living Room Jam">>)),
    Status = ba_join:status(),
    ?assertEqual([],[<<"grant">>,<<"kick_everyone">>,<<"on_air">>]--maps:get(privileges,Status)),
    ?assertEqual(<<"Living Room Jam">>, maps:get(name, Status)),
    ?assertEqual(authorized, maps:get(state, Status)),
    ?assertEqual({error, already_in_session}, ba_join:create(<<"Another">>,[URL],undefined)),
    {ok, Link} = ba_session:invite(null),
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
    ok=create(<<"Kick everyone privilege">>),
    Self=maps:get(id,ba_join:status()),Kick=ba_privileges:wire(kick_everyone),
    ok=ba_privileges:take(Self,Kick),
    ?assertNot(lists:member(<<"kick_everyone">>,maps:get(privileges,ba_join:status()))),
    ?assertEqual({error,kick_everyone_privilege_required},ba_join:kick_everyone()),
    ?assertEqual(authorized,maps:get(state,ba_join:status())),
    %% A grant holder's own request needs nobody else's approval.
    ok=ba_privileges:request(Kick),
    ok=ba_join:kick_everyone(),?assertEqual(#{state => idle},ba_join:status()).
%% A kick asks the Device to leave (PLAN 4d); it is not a Ban, and the
%% invitation link still admits it. The kicker stays in the Session.
kick_is_not_ban() ->
    ok=create(<<"Kick">>),
    Peer=binary:copy(<<"7">>,64),
    ok=ba_privileges:give(Peer,ba_privileges:wire(on_air)),
    ok=ba_session:revoke(Peer),
    ?assertEqual({error,invalid_revocation},ba_session:revoke(maps:get(id,ba_join:status()))),
    ?assertEqual(authorized,maps:get(state,ba_join:status())),
    ok=ba_join:kick_everyone().
leave_and_resume_owner() ->
    ok=create(<<"Remember ownership">>),
    Before=ba_join:status(),{ok,Link}=ba_session:invite(null),
    ok=ba_join:leave(),ok=ba_join:leave(),?assertEqual(#{state => idle},ba_join:status()),
    #{config := #{mode := join,invitation := Link}}=ba_device_store:load(session_connection,undefined),
    ok=ba_join:join(Link),After=ba_join:status(),
    ?assertEqual(maps:get(session,Before),maps:get(session,After)),
    ?assertEqual([],[<<"grant">>,<<"kick_everyone">>,<<"on_air">>]--maps:get(privileges,After)),
    ok=ba_join:leave(),#{config := Config}=ba_device_store:load(session_connection,undefined),
    ok=ba_join:start(Config),
    ok=ba_join:kick_everyone(),?assertEqual(undefined,ba_device_store:load(session_connection,undefined)).
