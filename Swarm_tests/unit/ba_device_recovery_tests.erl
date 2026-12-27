-module(ba_device_recovery_tests).
-behaviour(gen_server).
-include_lib("eunit/include/eunit.hrl").
-export([start_link/1,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).

%% A scoped trapping resource owner, like the native engine boundary. It must
%% be explicitly stopped when the Session tree shuts down.
start_link(Parent) -> gen_server:start_link(ba_session_scope:registration(ba_recovery_probe),?MODULE,Parent,[]).
init(Parent) -> process_flag(trap_exit,true),{ok,Parent}.
handle_call(token,_,S) -> {reply,ba_device_permission:enter(playback),S};
handle_call({revoke_permissions,_},_,S) -> {reply,ok,S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.
terminate(_,Parent) -> Parent ! {resource_stopped,self()},ok.

dependency_recovery_test_() ->
    [{atom_to_list(Fault),{timeout,15,fun() -> fixture(fun() -> recover(Fault) end) end}}
     || Fault <- [ba_permission_pg,ba_published_state,ba_local_graph,ba_sessions]].

parallel_session_names_test() -> fixture(fun() ->
    #{sessions := [#{id := A}]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{session_id := B}=ba_sessions:request(#{<<"method">> => <<"new_session">>}),
    First=scoped(A,ba_join),Second=scoped(B,ba_join),
    ?assertNotEqual(First,Second),
    ?assertEqual(lists:sort([First,Second]),lists:sort(ba_session_scope:all(ba_join))),
    exit(First,kill),
    await(fun() -> P=scoped(A,ba_join),is_pid(P) andalso P=/=First end),
    ?assertEqual(Second,scoped(B,ba_join)),
    ba_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => A}),
    await(fun() -> ba_session_scope:all(ba_join)=:=[Second] end)
end).

pending_work_follows_owner_test_() ->
    [{atom_to_list(Reason),{timeout,15,fun() -> fixture(fun() -> pending_work(Reason) end) end}}
     || Reason <- [normal,kill]].

pending_work(Reason) ->
    #{sessions := [#{id := Id}|_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(ba_sessions),Join=scoped(Id,ba_join),
    ok=sys:suspend(Join),
    Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
    {Ref,#{pid := Worker}}=pending(Owner,request),
    WorkerRef=monitor(process,Worker),
    case Reason of normal -> gen_server:stop(Owner,normal,5000);kill -> exit(Owner,kill) end,
    receive {'DOWN',WorkerRef,process,Worker,_} -> ok after 1000 -> error(work_survived_owner) end,
    ?assertEqual(owner_down,result(Client)),
    await(fun() -> is_pid(whereis(ba_sessions)) andalso whereis(ba_sessions)=/=Owner end),
    Before=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    %% An old monitor result cannot change a replacement local owner's view.
    whereis(ba_sessions) ! {'DOWN',Ref,process,Worker,{work_result,#{session => #{state => idle}}}},
    ?assertEqual(Before,ba_sessions:request(#{<<"method">> => <<"list_sessions">>})).

work_failure_does_not_kill_owner_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(ba_sessions),Join=scoped(Id,ba_join),ok=sys:suspend(Join),
    try
        Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
        {_,#{pid := Worker}}=pending(Owner,request),exit(Worker,kill),
        ?assertMatch(#{<<"error">> := <<"Session unavailable.">>},result(Client)),
        ?assertEqual(Owner,whereis(ba_sessions))
    after sys:resume(Join) end
end).

closed_scope_rejects_late_result_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(ba_sessions),Join=scoped(Id,ba_join),ok=sys:suspend(Join),
    Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
    _=pending(Owner,request),
    #{<<"error">> := null}=ba_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Id}),
    _=pending(Owner,close),
    ok=sys:resume(Join),
    ?assertMatch(#{<<"error">> := <<"No open Session.">>},result(Client)),
    #{sessions := Tabs}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    ?assertNot(lists:any(fun(#{id := Slot}) -> Slot=:=Id end,Tabs))
end).

%% Closing goes on in the background; joining the same Session again waits for it.
join_waits_for_close_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{<<"error">> := null,session_id := Target}=ba_sessions:request(#{<<"method">> => <<"create_session">>,<<"session">> => Id,
        <<"name">> => <<"Again">>,<<"receptions">> => [<<"ws://127.0.0.1:1/reception">>]}),
    #{<<"error">> := null,<<"result">> := Link}=ba_sessions:request(#{<<"method">> => <<"invitation">>,<<"session">> => Target}),
    Owner=whereis(ba_sessions),Join=scoped(Target,ba_join),ok=sys:suspend(Join),
    #{<<"error">> := null}=ba_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Target}),
    _=pending(Owner,close),
    #{session_id := Slot}=ba_sessions:request(#{<<"method">> => <<"new_session">>}),
    Client=client(#{<<"method">> => <<"join_session">>,<<"session">> => Slot,<<"invitation">> => Link}),
    _=pending(Owner,replace),
    ?assertEqual(Join,scoped(Target,ba_join)),
    ok=sys:resume(Join),
    ?assertMatch(#{<<"error">> := null,session_id := Target},result(Client)),
    ?assertNotEqual(Join,scoped(Target,ba_join))
end).

pending_tree_start_is_cancelled_test() -> fixture(fun() ->
    _=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(ba_sessions),Trees=whereis(ba_session_trees_sup),ok=sys:suspend(Trees),
    Client=client(#{<<"method">> => <<"new_session">>}),
    {_,#{pid := Worker}}=pending(Owner,new),Ref=monitor(process,Worker),
    ok=gen_server:stop(Owner,normal,5000),
    receive {'DOWN',Ref,process,Worker,_} -> ok after 1000 -> error(tree_start_survived_owner) end,
    ?assertEqual(owner_down,result(Client)),
    await(fun() -> is_pid(whereis(ba_session_trees_sup)) andalso whereis(ba_session_trees_sup)=/=Trees end),
    #{sessions := [_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>})
end).

client(Command) ->
    Parent=self(),spawn(fun() ->
        Reply=try ba_sessions:request(Command) catch exit:_ -> owner_down end,
        Parent ! {work_reply,self(),Reply}
    end).
result(Client) -> receive {work_reply,Client,Reply} -> Reply after 2000 -> error(no_work_reply) end.
pending(Owner,Kind) ->
    Find=fun() -> [{Ref,Job} || {Ref,#{kind := K}=Job} <- maps:to_list(maps:get(jobs,sys:get_state(Owner))),K=:=Kind] end,
    await(fun() -> Find()=/=[] end),
    [Job|_]=Find(),Job.

recover(Fault) ->
    #{sessions := [#{id := Blank}|_]}=ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{session_id := A}=ba_sessions:request(#{<<"method">> => <<"new_session">>}),
    #{session_id := B}=ba_sessions:request(#{<<"method">> => <<"new_session">>}),
    %% Simulate two saved Session IDs; no network/admission is needed to test
    %% restoration of their trees. The unsaved empty tab must not be resurrected.
    ok=ba_settings:put(open_sessions,[A,B]),
    OldTrees=[scoped(Id,ba_session_sup) || Id <- [Blank,A,B]],
    OldJoins=[scoped(Id,ba_join) || Id <- [A,B]],
    ok=ba_device_config:change(#{speaker => true},#{}),
    {ok,Resource}=resource(A),
    {ok,Token}=gen_server:call(Resource,token),
    Parent=self(),
    Stream=spawn(fun() -> ba_view_stream:run(fun(Event) -> Parent ! {recovery_view,Event} end) end),
    try
        await(fun() -> joined(Stream,undefined,ba_configuration_state) andalso joined(Stream,A,ba_join_state) end),
        Settings=whereis(ba_settings),Coordinator=whereis(ba_sessions),
        OldFault=whereis(Fault),
        exit(OldFault,kill),
        await(fun() -> is_pid(whereis(Fault)) andalso whereis(Fault)=/=OldFault
                      andalso is_pid(whereis(ba_sessions)) andalso whereis(ba_sessions)=/=Coordinator end),
        await(fun() -> lists:all(fun(P) -> not is_process_alive(P) end,[Resource|OldTrees++OldJoins]) end),
        receive {resource_stopped,Resource} -> ok after 1000 -> error(no_resource_stop) end,
        await(fun() -> lists:sort([Id || {{session,Id},P,_,_} <- supervisor:which_children(ba_session_trees_sup),is_pid(P)])=:=lists:sort([A,B]) end),
        ?assertEqual(Settings,whereis(ba_settings)),
        ?assert(is_pid(scoped(A,ba_join))),?assert(is_pid(scoped(B,ba_join))),
        ok=ba_session_scope:run(A,fun ba_sessions:disconnect_all/0),
        [?assertMatch(#{returning := true},sys:get_state(scoped(Id,ba_join))) || Id <- [A,B]],
        ?assertEqual([A,B],ba_settings:get(open_sessions,[])),
        ?assertEqual(undefined,scoped(Blank,ba_session_sup)),
        ?assertEqual(undefined,ba_session_scope:run(Blank,fun() -> ba_session_scope:table(ba_join_state) end)),
        ?assert(is_process_alive(Stream)),
        await(fun() -> joined(Stream,undefined,ba_configuration_state) andalso joined(Stream,A,ba_join_state) end),
        Marker=atom_to_binary(Fault),
        ok=ba_settings:put(ui,#{<<"recovery">> => Marker}),
        ok=ba_settings:put(mic_live,not ba_settings:get(mic_live,false)),
        await_view(Marker,erlang:monotonic_time(millisecond)+2000),
        %% Restored choices can issue fresh grants; stale generations cannot
        %% become valid under a replacement authority/permission group.
        await(fun() -> ba_device_permission:allowed(playback) end),
        case Fault of ba_sessions -> ok;_ -> ?assertNot(ba_device_permission:valid(playback,Token)) end,
        {ok,FreshResource}=resource(A),
        ?assertMatch({ok,_},gen_server:call(FreshResource,token)),
        ?assert(lists:member(FreshResource,pg:get_local_members(ba_permission_pg,speaker))),
        ok=ba_device_config:change(#{speaker => false},#{}),
        ?assertNot(ba_device_permission:allowed(playback))
    after exit(Stream,kill) end.

resource(Id) ->
    Parent=self(),
    supervisor:start_child(scoped(Id,ba_session_sup),
        #{id => recovery_probe,start => {?MODULE,start_link,[Parent]},restart => temporary}).
scoped(Id,Name) -> ba_session_scope:run(Id,fun() -> ba_session_scope:whereis(Name) end).
joined(Pid,Scope,Key) -> lists:member(Pid,pg:get_local_members(ba_published_state,{Scope,Key})).
await_view(Marker,Deadline) ->
    receive
        {recovery_view,{event,Body}} ->
            case json:decode(Body) of
                #{<<"type">> := <<"sessions">>,<<"ui">> := #{<<"recovery">> := Marker}} -> ok;
                _ -> await_view(Marker,Deadline)
            end
    after max(0,Deadline-erlang:monotonic_time(millisecond)) -> error(no_recovered_view_update)
    end.
await(F) -> await(F,300).
await(_,0) -> error(recovery_timeout);
await(F,N) ->
    Ready=try F() catch _:_ -> false end,
    case Ready of true -> ok;_ -> receive after 10 -> await(F,N-1) end end.

fixture(F) ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED","BA_DEFAULT_SETTINGS"]],
    Old=application:get_env(ba_device,device_default_preset),
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-recovery-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),
    os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$B)),os:putenv("BA_DEFAULT_SETTINGS",""),
    application:set_env(ba_device,device_default_preset,advanced),
    {ok,Sup}=swarm_device_sup:start_link(),unlink(Sup),
    try F() after
        _=try gen_server:stop(Sup,shutdown,5000) catch exit:noproc -> ok end,file:del_dir_r(Dir),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        case Old of undefined -> application:unset_env(ba_device,device_default_preset);{ok,V} -> application:set_env(ba_device,device_default_preset,V) end
    end.
