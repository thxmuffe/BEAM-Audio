-module(swarm_join_tests).
-include_lib("eunit/include/eunit.hrl").
-export([crash_child/0]).
crash_child() -> {ok,spawn_link(fun() -> receive crash -> exit({badmatch,<<"PRIVATE_EXCEPTION">>}) end end)}.

device_startup_restores_participation_test() ->
    _=application:load(ba_device),
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED","BA_PLATFORM"]],
    Dir=filename:join(os:getenv("TMPDIR",os:getenv("TEMP","/tmp")),
                      "ba-startup-"++integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("BA_STATE_DIR",Dir),
    os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$C)),
    os:unsetenv("BA_PLATFORM"),
    try
        FirstUrl= <<"ws://127.0.0.1:4000/reception">>,SecondUrl= <<"ws://127.0.0.1:4001/reception">>,
        Link=swarm_invitation:link(#{<<"authority">> => binary:copy(<<"A">>,64),<<"nonce">> => binary:copy(<<"B">>,32),
                                  <<"secret">> => binary:copy(<<"C">>,32),<<"receptions">> => [FirstUrl,SecondUrl]}),
        Command=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link,<<"reception">> => SecondUrl},
        {ok,#{<<"error">> := null,device := Device,session_id := Id,session := #{state := authorized,session := Id}}}=
            beamaudio:start(#{session => Command,consent => #{speaker => true}}),
        ?assertMatch(#{primary := SecondUrl},
            swarm_session_scope:run(Id,fun() -> swarm_device_store:load(receptions,undefined) end)),
        Peer=binary:copy(<<"7">>,64),
        ok=swarm_session_scope:run(Id,fun() -> swarm_session:forget(Peer) end),
        ok=swarm_settings:flush(),
        ok=application:stop(ba_device),
        ?assertEqual({none,previous},swarm_trace:report(1000,[],0,previous)),
        {ok,_}=beamaudio:start(),
        await_restored(Id,100),
        ?assertEqual([Peer],swarm_session_scope:run(Id,fun swarm_exclusions:avoided/0)),
        ?assert(maps:get(speaker,swarm_device_config:consent())),
        CleanDir=filename:join(Dir,"clean"),
        ?assertEqual({error,device_already_started},beamaudio:start_clean(CleanDir)),
        ok=application:stop(ba_device),
        ?assertEqual({error,eexist},beamaudio:start_clean(Dir)),
        {ok,_}=beamaudio:start_clean(CleanDir),
        #{device := CleanDevice,session := #{state := idle}}=
            swarm_sessions:request(#{<<"method">> => <<"snapshot">>}),
        ?assertNotEqual(Device,CleanDevice),
        ?assertNot(maps:get(speaker,swarm_device_config:consent())),
        ?assert(filelib:is_regular(filename:join(Dir,"user.device.config")))
    after
        application:stop(ba_device),
        application:stop(swarm),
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
         %% The Device as it starts: its one empty Session tab runs swarm_join.
         {ok,Pid}=swarm_device_sup:start_link(),unlink(Pid),
         #{session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"snapshot">>}),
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
      fun ban_needs_its_own_privilege/0,
      fun forget_and_ban_are_about_other_devices/0,
      fun bridge_json_protocol/0,
      fun owner_name_in_connection/0,fun creating_remote_control_marks_the_session/0,
      fun remote_control_authorizes_only_in_a_remote_control_session/0,
      fun remote_control_joins_the_new_session_and_leaves_the_old/0,
      fun group_join_finds_the_named_sessions_own_tab/0,
      fun remote_control_link_needs_the_setting/0,
      fun crash_notice_does_not_block_supervision/0,fun chat_restarts_alone/0,fun lanes_restart_alone/0]] end}.

%% Commands run in the Device's first Session tab, as the app's do.
in_first_tab() ->
    #{session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"snapshot">>}),
    put(swarm_session_scope,Id),ok.
%% Create as the app does: swarm_sessions moves the empty tab to the created
%% Session's own ID (it names this Device as creator); later calls run there.
create(Name) ->
    #{<<"error">> := null,session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => Name,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    put(swarm_session_scope,Id),ok.
%% End the test's Session as a Device that forgets it: stop and drop the return link.
end_session() ->
    #{session := Session}=swarm_join:status(),
    ok=swarm_join:forget_session(Session),
    ?assertEqual(#{state => idle},swarm_join:status()).
await_banned(Peer,0) -> error({not_banned,Peer});
await_banned(Peer,N) ->
    case swarm_gossip:banned(Peer) of true -> ok;false -> receive after 10 -> ok end,await_banned(Peer,N-1) end.
await_unbanned(Peer,0) -> error({still_banned,Peer});
await_unbanned(Peer,N) ->
    case swarm_gossip:banned(Peer) of false -> ok;true -> receive after 10 -> ok end,await_unbanned(Peer,N-1) end.

%% Creating with the remote_control option marks the Session's own status,
%% so a Device can tell it is in one without parsing its own invitation.
creating_remote_control_marks_the_session() ->
    #{<<"error">> := null,session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => <<"Remote Controlled by Paavo">>,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>],
        <<"remote_control">> => true}),
    put(swarm_session_scope,Id),
    ?assertEqual(true,maps:get(remote_control,swarm_session:status())),
    end_session(),
    create(<<"Ordinary">>),
    ?assertEqual(false,maps:get(remote_control,swarm_session:status())),
    end_session().

%% Only this Device's grant privilege in a Session it itself knows is remote
%% control lets it send a command there; the creator always holds grant.
remote_control_authorizes_only_in_a_remote_control_session() ->
    #{<<"error">> := null,session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => <<"Remote Controlled by Paavo">>,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>],
        <<"remote_control">> => true}),
    put(swarm_session_scope,Id),
    ?assertEqual(true,swarm_remote_control:authorized()),
    end_session(),
    create(<<"Ordinary">>),
    ?assertEqual(false,swarm_remote_control:authorized()),
    end_session().

%% A remote join: the Device ends up only in the remote control Session and
%% the new one, never still in the audio Session it held before.
remote_control_joins_the_new_session_and_leaves_the_old() ->
    #{<<"error">> := null,session_id := Control}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => <<"Remote Controlled by Paavo">>,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>],
        <<"remote_control">> => true}),
    #{session_id := Blank}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),
    #{<<"error">> := null,session_id := Old}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => <<"Old audio Session">>,<<"receptions">> => [<<"ws://127.0.0.1:4001/reception">>],
        <<"session">> => Blank}),
    put(swarm_session_scope,Control),
    ?assertEqual(lists:sort([Control,Old]),lists:sort(swarm_remote_control:held_sessions())),
    NewLink=swarm_invitation:link(#{<<"authority">> => binary:copy(<<"9">>,64),<<"nonce">> => binary:copy(<<"8">>,32),
                                   <<"secret">> => binary:copy(<<"7">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4002/reception">>]}),
    Target=swarm_remote_control:target(NewLink),
    Author=maps:get(id,swarm_session:status()),
    swarm_remote_control:gossip_event({delivered,#{author => Author,topic => <<"remote_command">>,value => #{<<"commands">> =>
        [#{<<"method">> => <<"join_session">>,<<"invitation">> => NewLink}]}}}),
    await_held(Control,[Control,Target],100),
    %% Back to the one blank tab every other test in this fixture starts from.
    #{<<"error">> := null}=swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Target}),
    #{<<"error">> := null}=swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Control}).
await_held(_,_,0) -> error(not_left);
await_held(Scope,Want,N) ->
    put(swarm_session_scope,Scope),
    case lists:sort(swarm_remote_control:held_sessions())=:=lists:sort(Want) of
        true -> ok;
        false -> timer:sleep(10),await_held(Scope,Want,N-1)
    end.

%% A group is only a local name for a link: it is resolved to whichever tab of
%% THIS Device already holds that Session, never asked for or guessed. Whether
%% a delivered join command is then carried out is already covered by
%% remote_control_joins_the_new_session_and_leaves_the_old, which calls
%% gossip_event directly; this only checks the routing group_join adds on top.
group_join_finds_the_named_sessions_own_tab() ->
    #{<<"error">> := null,session_id := Control}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,
        <<"name">> => <<"Remote Controlled by Paavo">>,<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>],
        <<"remote_control">> => true}),
    put(swarm_session_scope,Control),
    {ok,ControlLink}=swarm_session:invite(null),
    ?assertMatch(#{<<"error">> := null},swarm_sessions:request(#{<<"method">> => <<"group_set">>,
        <<"group">> => <<"remotes">>,<<"link">> => ControlLink})),
    ?assertMatch(#{<<"error">> := null,<<"result">> := #{<<"remotes">> := ControlLink}},
        swarm_sessions:request(#{<<"method">> => <<"group_list">>})),
    ?assertEqual(error,swarm_remote_groups:get(<<"no-such-group">>)),
    NewLink=swarm_invitation:link(#{<<"authority">> => binary:copy(<<"5">>,64),<<"nonce">> => binary:copy(<<"6">>,32),
                                   <<"secret">> => binary:copy(<<"7">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4003/reception">>]}),
    ?assertMatch(#{<<"error">> := <<"No such group.">>},
        swarm_sessions:request(#{<<"method">> => <<"group_send">>,<<"group">> => <<"wrong-name">>,<<"commands">> => [#{<<"method">> => <<"join_session">>,<<"invitation">> => NewLink}]})),
    ?assertMatch(#{<<"error">> := null},
        swarm_sessions:request(#{<<"method">> => <<"group_send">>,<<"group">> => <<"remotes">>,<<"commands">> => [#{<<"method">> => <<"join_session">>,<<"invitation">> => NewLink}]})),
    #{<<"error">> := null}=swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Control}),
    ?assertMatch(#{<<"error">> := null},
        swarm_sessions:request(#{<<"method">> => <<"group_forget">>,<<"group">> => <<"remotes">>})),
    ?assertEqual(#{},swarm_remote_groups:list()).
%% A remote control link needs this Device's consent: settings changes
%% accepted without asking, the setting itself, or approval with the join.
remote_control_link_needs_the_setting() ->
    Link=swarm_invitation:link(#{<<"authority">> => binary:copy(<<"3">>,64),<<"nonce">> => binary:copy(<<"2">>,32),
        <<"secret">> => binary:copy(<<"1">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4004/reception">>],
        <<"remote_control">> => true}),
    Join=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link},
    Joins=fun(Request) ->
        #{<<"error">> := null,session_id := Id}=swarm_sessions:request(Request),
        put(swarm_session_scope,Id),end_session()
    end,
    ok=swarm_device_config:auto_accept(false,#{}),
    ok=swarm_device_config:policy(config_requests,ask,#{}),
    ?assertMatch(#{<<"error">> := <<"remote_control_refused">>},swarm_sessions:request(Join)),
    ok=swarm_device_config:policy(config_requests,always,#{}),
    Joins(Join),
    ok=swarm_device_config:policy(config_requests,ask,#{}),
    Joins(Join#{<<"allow_remote_control">> => true}),
    %% The approval stays: the setting is now on.
    Joins(Join),
    {ok,_}=swarm_settings:configure(<<"allow_remote_control">>,<<"no">>),ok.
owner_name_in_connection() ->
    Join=swarm_session_scope:ref(swarm_join),Original=sys:get_state(Join),
    {Pub,Key}=crypto:generate_key(eddsa,ed25519),Id=binary:encode_hex(Pub),Nonce=binary:copy(<<"A">>,32),
    _=Key,Link=swarm_invitation:link(#{<<"authority">> => Id,<<"nonce">> => Nonce,
        <<"secret">> => binary:copy(<<"B">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]}),
    Saved=#{name => <<"Test">>,config => #{mode => join,invitation => Link}},
    sys:replace_state(Join,fun(S) -> S#{remembered := Saved,connection_state := unavailable} end),
    try
        Unknown=swarm_join:connection(),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Unknown),<<"Device ",(binary:part(Id,0,12))/binary>>)),
        Name = <<"MacBook Air | A1B2C3D4">>,
        gen_server:cast(Join,{peer_name,Id,Name}),
        Known=swarm_join:connection(),
        ?assertEqual(Name,maps:get(owner_name,Known)),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,Known),Name)),
        ?assertEqual(Name,maps:get(owner_name,swarm_device_store:load(session_connection,#{})))
    after sys:replace_state(Join,fun(_) -> Original end) end.

response_time_selection_survives_rejoin_and_ignores_adjustments_when_fixed() ->
    ok=create(<<"Response time">>),
    {ok,Link}=swarm_session:invite(null),
    try
        ?assertMatch({1500,true,_,true},ba_response_time:setting()),
        ok=ba_response_time:set(250),
        ok=ba_response_time:set(5000),
        {_,_,Revision,_}=ba_response_time:setting(),
        ok=ba_response_time:adjust_response_time(113,Revision),
        ?assertMatch({5000,false,_,true},ba_response_time:setting()),
        ok=swarm_join:leave(),
        ok=swarm_join:join(Link),
        ?assertMatch({5000,false,_,true},ba_response_time:setting()),
        ?assertMatch(#{offset_ms := 5000,automatic := false},ba_response_time:view()),
        ok=ba_response_time:set(<<"automatic">>),
        %% Automatic calibrates from the Response time in force, so it keeps 5000 until an adjustment.
        ?assertMatch({5000,true,_,true},ba_response_time:setting()),
        ok=ba_response_time:adjust_response_time(113,Revision),
        {5000,true,AutomaticRevision,true}=ba_response_time:setting(),
        %% Automatic adjustments are the product's (ba_response_policy): without it none is written.
        ok=ba_response_time:adjust_response_time(113,AutomaticRevision),
        ?assertMatch({5000,true,AutomaticRevision,true},ba_response_time:setting())
    after
        end_session()
    end.

crash_notice_does_not_block_supervision() ->
    ok=create(<<"Crash notice test">>),
    Chat=swarm_session_scope:whereis(swarm_chat),Sup=swarm_session_scope:ref(ba_session_device_sup),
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
    end_session(),
    ?assertMatch({error,_},logger:get_handler_config(swarm_chat)).
await_notice(0) -> error(no_chat_notice);
await_notice(N) ->
    case swarm_chat:history() of
        [#{text := <<"System: swarm_join_tests stopped (badmatch).">>}] -> ok;
        _ -> receive after 10 -> ok end,await_notice(N-1)
    end.

%% Chat is a lane of its own: it stops and starts alone, gets its lines back
%% from gossip, and while it is stuck the rest goes on.
chat_restarts_alone() ->
    ok=create(<<"Chat lane test">>),
    Others=fun() -> [{Id,Pid} || {Id,Pid,_,_} <- supervisor:which_children(swarm_session_scope:ref(swarm_session_runtime_sup)),Id=/=swarm_chat] end,
    Before=Others(),Chat=swarm_session_scope:whereis(swarm_chat),
    Long=binary:copy(<<"long ">>,400),
    ok=swarm_chat:send(<<"first">>),ok=swarm_chat:send(Long),
    ok=sys:suspend(Chat),
    ok=swarm_gossip:observe_now(session,<<"chat:",(binary:copy(<<"E">>,32))/binary>>,#{<<"text">> => <<"while stuck">>}),
    Ref=monitor(process,Chat),exit(Chat,kill),
    receive {'DOWN',Ref,process,Chat,killed} -> ok after 1000 -> error(chat_not_stopped) end,
    await_lines(lists:sort([<<"first">>,Long,<<"while stuck">>]),200),
    ?assertNotEqual(Chat,swarm_session_scope:whereis(swarm_chat)),
    ?assertEqual(Before,Others()),
    end_session().
%% Every gossip lane killed at once: each starts again, nothing else does, and
%% records reach their owners through the new ones.
lanes_restart_alone() ->
    ok=create(<<"Lanes test">>),
    Runtime=fun() -> [{Id,Pid} || {Id,Pid,_,_} <- supervisor:which_children(swarm_session_scope:ref(swarm_session_runtime_sup))] end,
    Lanes=[Lane || {Lane,_,_} <- swarm_gossip_owners:lanes()],
    Before=Runtime(),Old=[{Lane,swarm_session_scope:whereis(Lane)} || Lane <- Lanes],
    ?assert(lists:all(fun({_,Pid}) -> is_pid(Pid) end,Old)),
    [begin
        exit(Pid,kill),
        await_new(Lane,Pid,200)
     end || {Lane,Pid} <- Old],
    ok=swarm_chat:send(<<"through the new lane">>),
    await_lines([<<"through the new lane">>],200),
    ?assertEqual(Before,Runtime()),
    end_session().
await_new(Lane,_,0) -> error({lane_not_restarted,Lane});
await_new(Lane,Old,N) ->
    case swarm_session_scope:whereis(Lane) of
        Pid when is_pid(Pid),Pid=/=Old -> ok;
        _ -> receive after 10 -> ok end,await_new(Lane,Old,N-1)
    end.
await_lines(Expected,N) ->
    case lists:sort([T || #{text := T}=E <- swarm_chat:history(),maps:get(level,E,message)=:=message]) of
        Expected -> ok;
        Other when N=:=0 -> error({lines,Other});
        _ -> receive after 10 -> ok end,await_lines(Expected,N-1)
    end.

idle_and_lifecycle() ->
    ?assertEqual(#{state => idle}, swarm_join:status()),
    %% Ban needs a Session; the page's command says so instead of failing.
    #{<<"error">> := BanError}=swarm_sessions:request(#{<<"method">> => <<"ban_device">>,
        <<"device">> => binary:copy(<<"9">>,64),<<"banned">> => true}),
    ?assert(is_binary(BanError)),
    ?assertEqual(ok, swarm_join:leave()),
    URL = <<"ws://127.0.0.1:4000/reception">>,
    ?assertEqual(ok, create(<<"Living Room Jam">>)),
    Status = swarm_join:status(),
    ?assertEqual([],[<<"ban">>,<<"grant">>,<<"on_air">>]--maps:get(privileges,Status)),
    ?assertEqual(<<"Living Room Jam">>, maps:get(name, Status)),
    ?assertEqual(authorized, maps:get(state, Status)),
    ?assertEqual({error, already_in_session}, swarm_join:create(<<"Another">>,[URL],undefined)),
    {ok, Link} = swarm_session:invite(null),
    ?assert(is_binary(Link)),
    end_session().

bridge_json_protocol() ->
    %% The bridge takes the page's commands (device_api:methods(window)) and refuses the rest.
    %% Saved Devices and groups no longer exist; their old commands are refused.
    [begin
        Refused = json:decode(ba_bridge:request(json:encode(#{method => M, request_id => <<"r0">>}))),
        ?assertEqual(<<"Unsupported command.">>, maps:get(<<"error">>, Refused)),
        ?assertEqual(<<"r0">>, maps:get(<<"request_id">>, Refused))
     end || M <- [<<"list_contacts">>,<<"save_contact">>,<<"put_group">>]],
    ListRes = json:decode(ba_bridge:request(json:encode(#{method => <<"snapshot">>}))),
    ?assertEqual(null, maps:get(<<"error">>, ListRes)),
    ?assertEqual([<<"fresh">>,<<"sessions">>], lists:sort(maps:keys(maps:get(<<"contacts">>, ListRes)))),
    SnapReq = json:encode(#{method => <<"snapshot">>}),
    SnapRes = json:decode(ba_bridge:request(SnapReq)),
    ?assertEqual(<<"session_control">>, maps:get(<<"profile">>, SnapRes)),
    ?assertEqual(#{<<"state">> => <<"idle">>}, maps:get(<<"session">>, SnapRes)).

ban_needs_its_own_privilege() ->
    ok=create(<<"Ban privilege">>),
    Self=maps:get(id,swarm_join:status()),Ban=swarm_privileges:wire(ban),
    Peer=binary:copy(<<"7">>,64),
    ok=swarm_privileges:take(Self,Ban),
    ?assertNot(lists:member(Ban,maps:get(privileges,swarm_join:status()))),
    ?assertEqual({error,ban_privilege_required},swarm_session:ban(Peer,true)),
    ?assertNot(swarm_gossip:banned(Peer)),
    %% A grant holder's own request needs nobody else's approval.
    ok=swarm_privileges:request(Ban),
    ok=swarm_session:ban(Peer,true),await_banned(Peer,200),
    ?assertEqual([Peer],swarm_gossip:banned()),
    %% The banner stays in the Session; Unban lifts the ban.
    ?assertEqual(authorized,maps:get(state,swarm_join:status())),
    ok=swarm_session:ban(Peer,false),await_unbanned(Peer,200),
    end_session().
%% Forget is local and always allowed; neither Forget nor Ban applies to this Device.
forget_and_ban_are_about_other_devices() ->
    ok=create(<<"Forget">>),
    Self=maps:get(id,swarm_join:status()),Peer=binary:copy(<<"7">>,64),
    ok=swarm_session:forget(Peer),
    ?assert(swarm_exclusions:neighbour_blocked(Peer)),
    ?assertNot(swarm_exclusions:blocked(Peer)),
    {ok,Link}=swarm_session:invite(null),
    ok=swarm_join:leave(),ok=swarm_join:join(Link),
    ?assert(swarm_exclusions:neighbour_blocked(Peer)),
    ok=swarm_session:avoid(Peer,false),
    ?assertNot(swarm_exclusions:neighbour_blocked(Peer)),
    ?assertEqual({error,unknown_device},swarm_session:forget(Self)),
    ?assertEqual({error,unknown_device},swarm_session:ban(Self,true)),
    ?assertEqual({error,unknown_device},swarm_session:ban(<<"not a device">>,true)),
    ?assertEqual(authorized,maps:get(state,swarm_join:status())),
    end_session().
leave_and_resume_owner() ->
    ok=create(<<"Remember ownership">>),
    Before=swarm_join:status(),{ok,Link}=swarm_session:invite(null),
    ok=swarm_join:leave(),ok=swarm_join:leave(),?assertEqual(#{state => idle},swarm_join:status()),
    #{config := #{mode := join,invitation := Link}}=swarm_device_store:load(session_connection,undefined),
    ok=swarm_join:join(Link),After=swarm_join:status(),
    ?assertEqual(maps:get(session,Before),maps:get(session,After)),
    ?assertEqual([],[<<"ban">>,<<"grant">>,<<"on_air">>]--maps:get(privileges,After)),
    ok=swarm_join:leave(),#{config := Config}=swarm_device_store:load(session_connection,undefined),
    ok=swarm_join:start(Config),
    end_session(),?assertEqual(undefined,swarm_device_store:load(session_connection,undefined)).

%% Startup status is now a published read while the join worker restores.
await_restored(Id,0) -> error({session_not_restored,Id});
await_restored(Id,Attempts) ->
    case swarm_sessions:request(#{<<"method">> => <<"snapshot">>}) of
        #{session_id := Id,session := #{state := authorized,session := Id}} -> ok;
        _ -> timer:sleep(10),await_restored(Id,Attempts-1)
    end.

%% A remote control invitation is refused unless the Device allows it
%% (AVOIN plan, 2026-12-31); an ordinary invitation is never affected.
remote_control_invitation_needs_the_setting_test() ->
    Old=application:get_env(ba_device,allow_remote_control),
    I=#{<<"authority">> => binary:copy(<<"A">>,64),<<"nonce">> => binary:copy(<<"B">>,32),
        <<"secret">> => binary:copy(<<"C">>,32),<<"receptions">> => [<<"ws://127.0.0.1:4000/reception">>]},
    Ordinary=swarm_invitation:link(I),Controlled=swarm_invitation:link(I#{<<"remote_control">> => true}),
    Config=fun(Link) -> #{mode => join,invitation => Link} end,
    try
        application:unset_env(ba_device,allow_remote_control),
        ?assertEqual(false,swarm_join:remote_control_refused(Config(Ordinary))),
        ?assertEqual(true,swarm_join:remote_control_refused(Config(Controlled))),
        application:set_env(ba_device,allow_remote_control,always),
        ?assertEqual(false,swarm_join:remote_control_refused(Config(Controlled))),
        application:set_env(ba_device,allow_remote_control,no),
        ?assertEqual(true,swarm_join:remote_control_refused(Config(Controlled)))
    after
        case Old of {ok,V} -> application:set_env(ba_device,allow_remote_control,V);undefined -> application:unset_env(ba_device,allow_remote_control) end
    end.

%% The record format accepted from gossip, with no Session needed.
remote_command_gossip_record_test() ->
    {remote_command,promise,60000,Check}=swarm_remote_control:gossip_topic(<<"remote_command">>),
    Id=swarm_hex:random(16),
    Join=#{<<"method">> => <<"join_session">>,<<"invitation">> => <<"beamaudio://s/anything">>},
    Set=#{<<"method">> => <<"config">>,<<"key">> => <<"debug">>,<<"value">> => true},
    Record=fun(Commands) -> Check(#{<<"id">> => Id,<<"commands">> => Commands}) end,
    ?assertEqual(ok,Record([Join,Set])),
    %% Only the listed commands travel, and always as a bounded list.
    [?assertException(error,_,Record(Bad))
     || Bad <- [[],Join,[Set#{<<"method">> => <<"group_send">>}],[#{}],lists:duplicate(33,Set)]],
    ?assertEqual(undefined,swarm_remote_control:gossip_topic(<<"other">>)).
