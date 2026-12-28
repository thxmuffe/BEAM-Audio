-module(swarm_device_recovery_tests).
-behaviour(gen_server).
-include_lib("eunit/include/eunit.hrl").
-export([start_link/1,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).

%% A scoped trapping resource owner, like the native engine boundary. It must
%% be explicitly stopped when the Session tree shuts down.
start_link(Parent) -> gen_server:start_link(swarm_session_scope:registration(ba_recovery_probe),?MODULE,Parent,[]).
init(Parent) -> process_flag(trap_exit,true),{ok,Parent}.
handle_call(token,_,S) -> {reply,swarm_device_permission:enter(playback),S};
handle_call({revoke_permissions,_},_,S) -> {reply,ok,S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.
terminate(_,Parent) -> Parent ! {resource_stopped,self()},ok.

dependency_recovery_test_() ->
    [{atom_to_list(Fault),{timeout,15,fun() -> fixture(fun() -> recover(Fault) end) end}}
     || Fault <- [swarm_permission_pg,swarm_published_state,swarm_local_graph,swarm_sessions]].

%% A VM monitor failure leaves earlier Device workers alone. The shared
%% registry is a separate failure domain even when both roots coexist.
host_recovery_test() -> fixture(fun() ->
    Settings=whereis(swarm_settings),Sessions=whereis(swarm_sessions),
    Monitor=whereis(swarm_stall),
    {ok,Host}=swarm_devices:start_link(),unlink(Host),
    try
        {ok,D}=swarm_device:start(#{name => <<"Hosted">>}),
        Id=swarm_device:id(D),
        exit(Monitor,kill),
        await(fun() -> is_pid(whereis(swarm_stall)) andalso whereis(swarm_stall)=/=Monitor end),
        ?assertEqual(Id,swarm_device:id(D)),
        NewMonitor=whereis(swarm_stall),
        PG=whereis(swarm_devices_pg),
        exit(PG,kill),
        await(fun() -> is_pid(whereis(swarm_devices_pg)) andalso whereis(swarm_devices_pg)=/=PG end),
        ?assertError(device_stopped,swarm_device:id(D)),
        ?assertEqual(NewMonitor,whereis(swarm_stall)),
        {ok,Next}=swarm_device:start(#{name => <<"Hosted">>}),
        ok=device_shutdown(Host,Next)
    after
        case is_process_alive(Host) of true -> gen_server:stop(Host);false -> ok end
    end,
    ?assertEqual(Settings,whereis(swarm_settings)),
    ?assertEqual(Sessions,whereis(swarm_sessions))
end).

device_shutdown(Host,Device) ->
    ok=gen_server:stop(Host,shutdown,5000),
    ?assertError(device_stopped,swarm_device:id(Device)),
    ?assertEqual(undefined,whereis(swarm_devices_pg)).

parallel_session_names_test() -> fixture(fun() ->
    #{sessions := [#{id := A}]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{session_id := B}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),
    First=scoped(A,swarm_join),Second=scoped(B,swarm_join),
    ?assertNotEqual(First,Second),
    ?assertEqual(lists:sort([First,Second]),lists:sort(swarm_session_scope:all(swarm_join))),
    exit(First,kill),
    await(fun() -> P=scoped(A,swarm_join),is_pid(P) andalso P=/=First end),
    ?assertEqual(Second,scoped(B,swarm_join)),
    swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => A}),
    await(fun() -> swarm_session_scope:all(swarm_join)=:=[Second] end)
end).

pending_work_follows_owner_test_() ->
    [{atom_to_list(Reason),{timeout,15,fun() -> fixture(fun() -> pending_work(Reason) end) end}}
     || Reason <- [normal,kill]].

pending_work(Reason) ->
    #{sessions := [#{id := Id}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(swarm_sessions),Join=scoped(Id,swarm_join),
    ok=sys:suspend(Join),
    Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
    {Ref,#{pid := Worker}}=pending(Owner,request),
    WorkerRef=monitor(process,Worker),
    case Reason of normal -> gen_server:stop(Owner,normal,5000);kill -> exit(Owner,kill) end,
    receive {'DOWN',WorkerRef,process,Worker,_} -> ok after 1000 -> error(work_survived_owner) end,
    ?assertEqual(owner_down,result(Client)),
    await(fun() -> is_pid(whereis(swarm_sessions)) andalso whereis(swarm_sessions)=/=Owner end),
    Before=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    %% An old monitor result cannot change a replacement local owner's view.
    whereis(swarm_sessions) ! {'DOWN',Ref,process,Worker,{work_result,#{session => #{state => idle}}}},
    ?assertEqual(Before,swarm_sessions:request(#{<<"method">> => <<"list_sessions">>})).

work_failure_does_not_kill_owner_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(swarm_sessions),Join=scoped(Id,swarm_join),ok=sys:suspend(Join),
    try
        Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
        {_,#{pid := Worker}}=pending(Owner,request),exit(Worker,kill),
        ?assertMatch(#{<<"error">> := <<"Session unavailable.">>},result(Client)),
        ?assertEqual(Owner,whereis(swarm_sessions))
    after sys:resume(Join) end
end).

closed_scope_rejects_late_result_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(swarm_sessions),Join=scoped(Id,swarm_join),ok=sys:suspend(Join),
    Client=client(#{<<"method">> => <<"leave_session">>,<<"session">> => Id}),
    _=pending(Owner,request),
    #{<<"error">> := null}=swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Id}),
    _=pending(Owner,close),
    ok=sys:resume(Join),
    ?assertMatch(#{<<"error">> := <<"No open Session.">>},result(Client)),
    #{sessions := Tabs}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    ?assertNot(lists:any(fun(#{id := Slot}) -> Slot=:=Id end,Tabs))
end).

%% Closing goes on in the background; joining the same Session again waits for it.
join_waits_for_close_test() -> fixture(fun() ->
    #{sessions := [#{id := Id}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{<<"error">> := null,session_id := Target}=swarm_sessions:request(#{<<"method">> => <<"create_session">>,<<"session">> => Id,
        <<"name">> => <<"Again">>,<<"receptions">> => [<<"ws://127.0.0.1:1/reception">>]}),
    #{<<"error">> := null,<<"result">> := Link}=swarm_sessions:request(#{<<"method">> => <<"invitation">>,<<"session">> => Target}),
    Owner=whereis(swarm_sessions),Join=scoped(Target,swarm_join),ok=sys:suspend(Join),
    #{<<"error">> := null}=swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Target}),
    _=pending(Owner,close),
    #{session_id := Slot}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),
    Client=client(#{<<"method">> => <<"join_session">>,<<"session">> => Slot,<<"invitation">> => Link}),
    _=pending(Owner,replace),
    ?assertEqual(Join,scoped(Target,swarm_join)),
    ok=sys:resume(Join),
    ?assertMatch(#{<<"error">> := null,session_id := Target},result(Client)),
    ?assertNotEqual(Join,scoped(Target,swarm_join))
end).

pending_tree_start_is_cancelled_test() -> fixture(fun() ->
    _=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Owner=whereis(swarm_sessions),Trees=whereis(swarm_session_trees_sup),ok=sys:suspend(Trees),
    Client=client(#{<<"method">> => <<"new_session">>}),
    {_,#{pid := Worker}}=pending(Owner,new),Ref=monitor(process,Worker),
    ok=gen_server:stop(Owner,normal,5000),
    receive {'DOWN',Ref,process,Worker,_} -> ok after 1000 -> error(tree_start_survived_owner) end,
    ?assertEqual(owner_down,result(Client)),
    await(fun() -> is_pid(whereis(swarm_session_trees_sup)) andalso whereis(swarm_session_trees_sup)=/=Trees end),
    #{sessions := [_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>})
end).

client(Command) ->
    Parent=self(),spawn(fun() ->
        Reply=try swarm_sessions:request(Command) catch exit:_ -> owner_down end,
        Parent ! {work_reply,self(),Reply}
    end).
result(Client) -> receive {work_reply,Client,Reply} -> Reply after 2000 -> error(no_work_reply) end.
pending(Owner,Kind) ->
    Find=fun() -> [{Ref,Job} || {Ref,#{kind := K}=Job} <- maps:to_list(maps:get(jobs,sys:get_state(Owner))),K=:=Kind] end,
    await(fun() -> Find()=/=[] end),
    [Job|_]=Find(),Job.

recover(Fault) ->
    #{sessions := [#{id := Blank}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    #{session_id := A}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),
    #{session_id := B}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),
    %% Simulate two saved Session IDs; no network/admission is needed to test
    %% restoration of their trees. The unsaved empty tab must not be resurrected.
    ok=swarm_settings:put(open_sessions,[A,B]),
    OldTrees=[scoped(Id,swarm_session_sup) || Id <- [Blank,A,B]],
    OldJoins=[scoped(Id,swarm_join) || Id <- [A,B]],
    ok=swarm_device_config:change(#{speaker => true},#{}),
    {ok,Resource}=resource(A),
    {ok,Token}=gen_server:call(Resource,token),
    Parent=self(),
    Stream=spawn(fun() -> ba_view_stream:run(fun(Event) -> Parent ! {recovery_view,Event} end) end),
    try
        await(fun() -> joined(Stream,undefined,swarm_configuration_state) andalso joined(Stream,A,swarm_join_state) end),
        Settings=whereis(swarm_settings),Coordinator=whereis(swarm_sessions),
        OldFault=whereis(Fault),
        exit(OldFault,kill),
        await(fun() -> is_pid(whereis(Fault)) andalso whereis(Fault)=/=OldFault
                      andalso is_pid(whereis(swarm_sessions)) andalso whereis(swarm_sessions)=/=Coordinator end),
        await(fun() -> lists:all(fun(P) -> not is_process_alive(P) end,[Resource|OldTrees++OldJoins]) end),
        receive {resource_stopped,Resource} -> ok after 1000 -> error(no_resource_stop) end,
        await(fun() -> lists:sort([Id || {{session,Id},P,_,_} <- supervisor:which_children(swarm_session_trees_sup),is_pid(P)])=:=lists:sort([A,B]) end),
        ?assertEqual(Settings,whereis(swarm_settings)),
        ?assert(is_pid(scoped(A,swarm_join))),?assert(is_pid(scoped(B,swarm_join))),
        ok=swarm_session_scope:run(A,fun swarm_sessions:disconnect_all/0),
        [?assertMatch(#{returning := true},sys:get_state(scoped(Id,swarm_join))) || Id <- [A,B]],
        ?assertEqual([A,B],swarm_settings:get(open_sessions,[])),
        ?assertEqual(undefined,scoped(Blank,swarm_session_sup)),
        ?assertEqual(undefined,swarm_session_scope:run(Blank,fun() -> swarm_session_scope:table(swarm_join_state) end)),
        ?assert(is_process_alive(Stream)),
        await(fun() -> joined(Stream,undefined,swarm_configuration_state) andalso joined(Stream,A,swarm_join_state) end),
        Marker=atom_to_binary(Fault),
        ok=swarm_settings:put(ui,#{<<"recovery">> => Marker}),
        ok=swarm_settings:put(mic_live,not swarm_settings:get(mic_live,false)),
        await_view(Marker,erlang:monotonic_time(millisecond)+2000),
        %% Restored choices can issue fresh grants; stale generations cannot
        %% become valid under a replacement authority/permission group.
        await(fun() -> swarm_device_permission:allowed(playback) end),
        case Fault of swarm_sessions -> ok;_ -> ?assertNot(swarm_device_permission:valid(playback,Token)) end,
        {ok,FreshResource}=resource(A),
        ?assertMatch({ok,_},gen_server:call(FreshResource,token)),
        ?assert(lists:member(FreshResource,pg:get_local_members(swarm_permission_pg,speaker))),
        ok=swarm_device_config:change(#{speaker => false},#{}),
        ?assertNot(swarm_device_permission:allowed(playback))
    after exit(Stream,kill) end.

resource(Id) ->
    Parent=self(),
    supervisor:start_child(scoped(Id,swarm_session_sup),
        #{id => recovery_probe,start => {?MODULE,start_link,[Parent]},restart => temporary}).
scoped(Id,Name) -> swarm_session_scope:run(Id,fun() -> swarm_session_scope:whereis(Name) end).
joined(Pid,Scope,Key) -> lists:member(Pid,pg:get_local_members(swarm_published_state,{Scope,Key})).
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
