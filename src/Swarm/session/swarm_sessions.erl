%% Device-local tabs over invitation/gossip scopes, not a remote Session entity.
%% Each scope isolates local neighbour/gossip workers and saved state; identity,
%% address book and Reception connections are shared. At least one empty tab
%% exists so commands always have a local scope to run in.
-module(swarm_sessions).
-behaviour(gen_server).
-export([start_link/1,request/1,discard/1,forget/1,disconnect_all/0,remember_peer/2,forget_peer/2,connected_peers/1,tabs/0,all_tabs/0,ended/1,cancellable_collection/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
%% Api is the module whose request/1 answers a command inside a tab's scope.
start_link(Api) -> swarm_device_scope:start_link(?MODULE,Api).
request(Command) ->
    case swarm_device_scope:ref(?MODULE) of
        undefined -> #{<<"error">> => <<"This Device has no Session supervisor.">>};
        Server -> gen_server:call(Server,{request,Command},request_timeout(Command))
    end.
request_timeout(#{<<"method">> := M}) when M=:=<<"session_report">>;M=:=<<"audio_endpoints">>;M=:=<<"session_clocks">> -> 90000;
request_timeout(#{<<"method">> := <<"analysis_result">>,<<"timeout_ms">> := Ms})
        when is_integer(Ms),Ms>0,Ms=<120000 -> max(30000,Ms+5000);
request_timeout(#{<<"method">> := Method,<<"t_max_ms">> := Ms})
        when (Method=:=<<"session_devices">> orelse Method=:=<<"monitor">> orelse Method=:=<<"session_connection_graph">>),is_integer(Ms),Ms>0,Ms=<120000 -> max(30000,Ms+5000);
%% An assistant tool call waits as long as the command it runs.
request_timeout(#{<<"method">> := <<"assistant_tool">>,<<"call">> := #{<<"arguments">> := #{<<"method">> := M}=Args}}) ->
    case maps:get(<<"params">>,Args,#{}) of
        P when is_map(P) -> request_timeout(P#{<<"method">> => M})+5000;
        _ -> 30000
    end;
request_timeout(_) -> 30000.

%% Only observation work follows the local reader's connection lifetime.
%% A submitted mutation must survive its caller closing a terminal.
cancellable_collection(#{<<"method">> := Method}) ->
    lists:member(Method,[<<"inspect">>,<<"monitor">>,<<"session_report">>,<<"audio_endpoints">>,<<"session_clocks">>,
                        <<"session_devices">>,<<"session_connection_graph">>]);
cancellable_collection(_) -> false.

%% The Sessions a person sees. A system tab (swarm_jobs) is an ordinary tab
%% that is listed nowhere and not saved to be opened again.
tabs() -> visible(all_tabs()).
visible(Tabs) -> [Tab || Tab <- Tabs,not maps:get(system,Tab,false)].
all_tabs() ->
    case swarm_published_state:read_shared(swarm_session_tabs) of
        {ok,#{value := Tabs}} -> Tabs;
        unknown -> []
    end.

%% Connections made by this Device during this run, across Session tab restarts.
ended(Scope) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{ended,Scope}).
remember_peer(Session,Peer) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{connected,Session,Peer}).
forget_peer(Session,Peer) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{forget_peer,Session,Peer}).
connected_peers(Session) ->
    try [Peer || {_,Peer} <- ets:lookup(swarm_device_scope:table(swarm_connected_peers),Session)]
    catch error:badarg -> [] end.
%% Clear every scope's copy, through its owner when running, so a late
%% checkpoint cannot restore forgotten rights.
forget(Session) ->
    gen_server:cast(swarm_device_scope:ref(?MODULE),{forget_connections,Session}),
    Scopes=lists:usort([Session|[Id || #{id := Id,session := B} <- all_tabs(),B=:=Session]]),
    lists:foreach(fun(Scope) ->
        in(Scope,fun() -> case swarm_session_scope:whereis(swarm_join) of
            undefined -> ok=swarm_join:forget_local(Session);
            %% A scope that is closing (close_session stops it in the
            %% background) may stop during the call: forget in the store directly.
            _ -> try ok=swarm_join:forget_session(Session) catch exit:_ -> ok=swarm_join:forget_local(Session) end
        end end)
    end,Scopes),ok.
%% This Device leaving every open Session (the app or CLI is quitting).
disconnect_all() ->
    [try swarm_join:disconnect(Id) catch exit:_ -> ok end
     || #{id := Id,session := Session} <- all_tabs(),is_binary(Session)],ok.
%% Tab metadata is a view, not return authority: each restored worker's
%% snapshot supplies its current Session identity.
init({Device,Api}) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    process_flag(trap_exit,true),
    swarm_device_scope:new_table(swarm_connected_peers,[named_table,protected,bag,{read_concurrency,true}]),
    Saved=[#{id => B,name => <<"New Session">>,session => B}
           || B <- swarm_settings:get(open_sessions,[]),is_binary(B)],
    _=swarm_published_state:open(swarm_session_tabs),
    ok=swarm_published_state:publish(swarm_session_tabs,Saved),
    self() ! restore,{ok,#{tabs => Saved,jobs => #{},api => Api}}.
handle_info(restore,#{tabs := Tabs}=S) ->
    [start(Id) || #{id := Id} <- Tabs],
    Owner=self(),
    Next=lists:foldl(fun(#{id := Id,session := Session},Acc) when is_binary(Session) ->
        work(#{kind => restore,ids => []},fun() -> rejoin(Owner,Id,Session) end,Acc);
        (_,Acc) -> Acc
    end,S,Tabs),
    {noreply,at_least_one(Next)};
handle_info({'DOWN',Ref,process,_,Outcome},#{jobs := Jobs}=S) when is_map_key(Ref,Jobs) ->
    {Job,Pending}=maps:take(Ref,Jobs),
    [demonitor(M,[flush]) || {ok,M} <- [maps:find(caller_monitor,Job)]],
    {noreply,finish_work(Job,Outcome,S#{jobs := Pending})};
handle_info({'DOWN',Ref,process,_,_},#{jobs := Jobs}=S) ->
    [exit(Pid,kill) || #{caller_monitor := M,pid := Pid} <- maps:values(Jobs),M=:=Ref],
    {noreply,S};
handle_info({'EXIT',_,_},S) -> {noreply,S};
handle_info(_,S) -> {noreply,S}.
%% A configured Session with no checkpoint can bootstrap from a saved link.
%% Leave and Ban write an explicit undefined checkpoint to clear return intent.
%% An existing connection checkpoint is restored by swarm_join.
rejoin(Owner,Id,Session) ->
    try
        unconfigured=in(Id,fun() -> swarm_device_store:load(session_connection,unconfigured) end),
        #{sessions := Saved}=swarm_saved_sessions:list(),
        #{link := Link}=maps:get(Session,Saved),
        true=is_binary(Link),
        Command=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link,<<"session">> => Id},
        gen_server:call(Owner,{request,Command},request_timeout(Command))
    catch _:_ -> ok end.
handle_cast({connected,Session,Peer},S) ->
    case lists:member(Peer,connected_peers(Session)) of
        false -> ets:insert(swarm_device_scope:table(swarm_connected_peers),{Session,Peer}),swarm_published_state:notify(swarm_connected_peers);
        true -> ok
    end,{noreply,S};
handle_cast({forget_peer,Session,Peer},S) ->
    ets:delete_object(swarm_device_scope:table(swarm_connected_peers),{Session,Peer}),swarm_published_state:notify(swarm_connected_peers),{noreply,S};
handle_cast({forget_connections,Session},S) ->
    ets:delete(swarm_device_scope:table(swarm_connected_peers),Session),swarm_published_state:notify(swarm_connected_peers),{noreply,S};
handle_cast({ended,Id},#{tabs := Tabs}=S) ->
    Next=[case maps:get(id,Tab) of Id -> Tab#{name := <<"New Session">>,session := null};_ -> Tab end || Tab <- Tabs],
    {noreply,save_changed(S,S#{tabs := Next})};
handle_cast(_,S) -> {noreply,S}.
handle_call({request,#{<<"method">> := <<"list_sessions">>}=Command},_,S) ->
    {reply,metadata(null,#{},S,Command),S};
handle_call({request,#{<<"method">> := <<"new_session">>}=Command},From,S) ->
    Nonce=swarm_hex:random(16),
    Create=maps:get(<<"create">>,Command,false),
    Id=case Create of
        true -> swarm_invitation:session_id(swarm_authentication:device_id(),Nonce);
        false -> Nonce
    end,
    Job=#{kind => new,ids => [Id],id => Id,from => From,command => Command,create => Create},
    Trees=swarm_device_scope:where(swarm_session_trees_sup),
    Temporary=maps:get(<<"system">>,Command,false)=:=true,
    {noreply,work(Job,fun() -> new_session(maps:get(api,S),Trees,Id,Create,Nonce,Temporary) end,S)};
handle_call({request,#{<<"method">> := <<"close_session">>,<<"session">> := Id}=Command},_,#{tabs := Tabs}=S) ->
    case lists:any(fun(D) -> maps:get(id,D)=:=Id end,Tabs) andalso not busy(Id,S) of
        false -> {reply,metadata(null,#{<<"error">> => <<"Unknown Session.">>},S,Command),S};
        true ->
            %% The tab goes at once; leaving and stopping its workers can take
            %% seconds, so they run outside this process (Nothing waits).
            Trees=swarm_device_scope:where(swarm_session_trees_sup),
            Temporary=is_system(Id,Tabs),
            Closing=work(#{kind => close,ids => [Id]},fun() ->
                try in(Id,fun swarm_join:leave/0) catch exit:_ -> ok end,stop(Trees,Id),
                Temporary andalso discard(Id)
            end,S),
            Next=at_least_one(Closing#{tabs := [D || D <- Tabs,maps:get(id,D)=/=Id]}),
            {reply,metadata(null,#{},Next,Command),Next}
    end;
handle_call({request,Command},From,#{tabs := Tabs}=S) ->
    Default=case visible(Tabs) of [#{id := I}|_] -> I;[] -> null end,
    Id=maps:get(<<"session">>,Command,Default),
    case lists:any(fun(D) -> maps:get(id,D)=:=Id end,Tabs) andalso not busy(Id,S) of
        false -> {reply,metadata(null,#{<<"error">> => <<"No open Session.">>},S,Command),S};
        true ->
            case prepare(Id,Command,S) of
                {error,Message} -> {reply,metadata(Id,#{<<"error">> => Message},S,Command),S};
                {ready,Selected} -> run(Selected,Command,From,S);
                {replace,Selected,Start,Rewritten} ->
                    Job=#{kind => replace,ids => [Id,Selected],id => Selected,old => Id,start => Start,
                          from => From,command => Rewritten},
                    Trees=swarm_device_scope:where(swarm_session_trees_sup),Closing=closing(Selected,S),
                    Temporary=is_system(Id,Tabs),
                    {noreply,work(Job,fun() ->
                        finished(Closing),Temporary andalso Start andalso swarm_device_store:mark_temporary(Selected),
                        Replaced=replace_session(Trees,Id,Selected,Start),
                        Temporary andalso discard(Id),Replaced
                    end,S)}
            end
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
run(Selected,Command,From,S) ->
    Job=#{kind => request,ids => [],id => Selected,from => From,command => Command},
    Api=maps:get(api,S),
    {noreply,work(Job,fun() ->
        try in(Selected,fun() -> dispatch(Api,Command) end)
        catch _:_ -> #{<<"error">> => <<"Session unavailable.">>} end
    end,S)}.

finish_request(Id,Reply,Command,#{tabs := Tabs}=S) ->
    Next=case maps:get(session,Reply,undefined) of
        #{state := Transition} when Transition=:=joining;Transition=:=leaving;Transition=:=ending -> S;
        #{state := idle} -> save_changed(S,S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{name := <<"New Session">>,session := null};false -> D end || D <- Tabs]});
        #{name := Name,session := Session} -> save_changed(S,S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{name := Name,session := Session};false -> D end || D <- Tabs]});
        _ -> S
    end,
    {metadata(Id,Reply,Next,Command),Next}.

busy(Id,#{jobs := Jobs}) ->
    lists:any(fun(#{ids := Ids}) -> lists:member(Id,Ids) end,maps:values(Jobs)).
%% The workers still leaving and stopping a Session whose tab is already closed.
closing(Id,#{jobs := Jobs}) -> [Pid || #{kind := close,ids := Ids,pid := Pid} <- maps:values(Jobs),lists:member(Id,Ids)].
finished(Pids) -> [receive {'DOWN',Ref,process,_,_} -> ok end || Ref <- [monitor(process,Pid) || Pid <- Pids]],ok.
work(Job,Work,#{jobs := Jobs}=S) ->
    {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() -> exit({work_result,Work()}) end),
    Owned=case Job of
        #{kind := request,command := Command,from := {Caller,_}} ->
            case cancellable_collection(Command) of
                true -> Job#{caller_monitor => monitor(process,Caller)};
                false -> Job
            end;
        _ -> Job
    end,
    S#{jobs := Jobs#{Ref => Owned#{pid => Pid}}}.

%% Links stop work on an abnormal owner exit. Normal shutdown needs explicit
%% cancellation too; wait for DOWN before the supervisor replaces this owner.
terminate(_,#{jobs := Jobs}) ->
    [exit(Pid,kill) || #{pid := Pid} <- maps:values(Jobs)],
    [receive {'DOWN',Ref,process,_,_} -> ok end || Ref <- maps:keys(Jobs)],ok.

new_session(Api,Trees,Id,Create,Nonce,Temporary) ->
    Temporary andalso swarm_device_store:mark_temporary(Id),
    case start(Trees,Id) of
        ok when Create ->
            Reply=try in(Id,fun() -> Api:request(#{<<"method">> => <<"create_session">>,
                <<"name">> => <<"New Session">>,<<"receptions">> => [swarm_invitation:default_reception()],
                <<"nonce">> => Nonce}) end)
            catch _:_ -> #{<<"error">> => <<"Could not create Session.">>} end,
            case maps:get(<<"error">>,Reply,null) of
                null -> {ok,Reply};
                _ -> stop(Trees,Id),{error,Reply}
            end;
        ok -> {ok,#{}};
        {error,_} -> {error,#{<<"error">> => <<"Could not start Session.">>}}
    end.
replace_session(Trees,Old,Id,true) ->
    case start(Trees,Id) of ok -> stop(Trees,Old),ok;{error,_}=Error -> Error end;
replace_session(Trees,Old,_,false) -> stop(Trees,Old),ok.

finish_work(#{kind := request,id := Id,from := From,command := Command},Outcome,#{tabs := Tabs}=S) ->
    Current=lists:any(fun(#{id := Slot}) -> Slot=:=Id end,Tabs) andalso not busy(Id,S),
    Reply=case {Current,Outcome} of
        {true,{work_result,Value}} -> Value;
        {true,_} -> #{<<"error">> => <<"Session unavailable.">>};
        {false,_} -> #{<<"error">> => <<"No open Session.">>}
    end,
    {Result,Next}=case Current of
        true -> finish_request(Id,Reply,Command,S);
        false -> {metadata(Id,Reply,S,Command),S}
    end,
    gen_server:reply(From,Result),Next;
finish_work(#{kind := new,id := Id,from := From,command := Command,create := Create},
                 {work_result,{ok,Reply}},#{tabs := Tabs}=S) ->
    Session=case Create of true -> Id;false -> null end,
    Tab=#{id => Id,name => <<"New Session">>,session => Session},
    Marked=case Command of #{<<"system">> := true} -> Tab#{system => true};_ -> Tab end,
    Next=save(S#{tabs := Tabs++[Marked]}),
    gen_server:reply(From,metadata(Id,Reply,Next,Command)),Next;
finish_work(#{kind := replace,id := Id,old := Old,start := Start,from := From,command := Command},
                 {work_result,ok},#{tabs := Tabs}=S) ->
    Replaced=case Start of
        true -> [case maps:get(id,Tab) of Old -> Tab#{id := Id};_ -> Tab end || Tab <- Tabs];
        false -> [Tab || #{id := Slot}=Tab <- Tabs,Slot=/=Old]
    end,
    {noreply,Next}=run(Id,Command,From,save(S#{tabs := Replaced})),Next;
finish_work(#{from := From,command := Command},Outcome,S) ->
    Reply=case Outcome of
        {work_result,{error,Reason}} when is_map(Reason) -> Reason;
        _ -> #{<<"error">> => <<"Could not start Session.">>}
    end,
    gen_server:reply(From,metadata(null,Reply,S,Command)),S;
finish_work(#{kind := Kind},{work_result,_},S) when Kind=:=close;Kind=:=restore -> S;
finish_work(#{kind := Kind},_,S) ->
    logger:warning("Local ~p work stopped before completion.",[Kind]),S.

in(Id,F) -> swarm_session_scope:run(Id,F).
%% An empty tab, so the Device always has a scope for its commands.
at_least_one(#{tabs := Tabs}=S) ->
    case visible(Tabs) of
        [] -> Id=swarm_hex:random(16),
            ok=start(Id),save(S#{tabs := [#{id => Id,name => <<"New Session">>,session => null}|Tabs]});
        _ -> save(S)
    end.
start(Id) -> start(swarm_device_scope:where(swarm_session_trees_sup),Id).
start(Trees,Id) ->
    Spec=#{id => {session,Id},start => {swarm_session_sup,start_link,[Id]},type => supervisor,shutdown => infinity},
    case supervisor:start_child(Trees,Spec) of
        {ok,_} -> ok;{error,{already_started,_}} -> ok;Error -> Error
    end.
stop(Trees,Id) -> supervisor:terminate_child(Trees,{session,Id}),supervisor:delete_child(Trees,{session,Id}),swarm_session_scope:clear(Id).
save_changed(#{tabs := Tabs},#{tabs := Tabs}=S) -> S;
save_changed(_,S) -> save(S).
%% open_sessions lists the IDs of the Sessions to join at start; empty slots
%% and obsolete formats are not kept.
save(#{tabs := Tabs}=S) ->
    ok=swarm_settings:put(open_sessions,[B || #{session := B} <- visible(Tabs),is_binary(B)]),
    ok=swarm_published_state:publish(swarm_session_tabs,Tabs),S.
metadata(Id,Reply,#{tabs := Tabs},Command) ->
    Base=#{<<"error">> => null,session_id => Id,sessions => visible(Tabs),supports_sessions => true},
    maps:merge(maps:merge(Base,Reply),maps:with([<<"request_id">>],Command)).
prepare(Id,#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command,#{tabs := Tabs}=S) ->
    try
        {_,#{<<"session">> := Target,<<"receptions">> := URLs}}=swarm_invitation:parse_invitation(Link),
        true=lists:member(maps:get(<<"reception">>,Command,hd(URLs)),URLs),
        %% A Session closed a moment ago may be joined again: the join waits for its close.
        false=busy(Target,S#{jobs := maps:filter(fun(_,#{kind := Kind}) -> Kind=/=close end,maps:get(jobs,S))}),
        Existing=[Slot || #{id := Slot}=D <- Tabs,maps:get(session,D,null)=:=Target orelse Slot=:=Target],
        case Existing of
            [Id|_] -> {ready,Id};
            [Selected|_] ->
                case blank(Id,Tabs) of
                    true -> {replace,Selected,false,Command};
                    false -> {error,<<"Leave this Session before joining another.">>}
                end;
            [] ->
                true=blank(Id,Tabs),
                {replace,Target,true,Command}
        end
    catch _:_ -> {error,<<"Invalid invitation or Session unavailable.">>} end;
%% A created Session's ID names its creator, so an empty slot takes that ID.
%% A named group (swarm_remote_groups) is only ever a local shorthand for the
%% Session its saved link names; this Device must already be a member, found
%% among its own tabs, never guessed or asked for.
prepare(_,#{<<"method">> := <<"group_send">>,<<"group">> := Name},#{tabs := Tabs}) ->
    case swarm_remote_groups:get(Name) of
        {ok,Link} ->
            try
                {_,#{<<"session">> := Target}}=swarm_invitation:parse_invitation(Link),
                case [Slot || #{id := Slot,session := S} <- Tabs,S=:=Target] of
                    [Slot|_] -> {ready,Slot};
                    [] -> {error,<<"Not a member of that group's Session on this Device.">>}
                end
            catch _:_ -> {error,<<"The group's saved link no longer parses.">>} end;
        error -> {error,<<"No such group.">>}
    end;
%% A system Session brings its nonce (swarm_jobs), which names its ID.
prepare(Id,#{<<"method">> := <<"create_session">>}=Command,#{tabs := Tabs}) ->
    case blank(Id,Tabs) of
        false -> {ready,Id};
        true ->
            Nonce=case Command of #{<<"nonce">> := Given} -> Given;_ -> swarm_hex:random(16) end,
            case swarm_invitation:session_id(swarm_authentication:device_id(),Nonce) of
                Id -> {ready,Id};
                Target -> {replace,Target,true,Command#{<<"nonce">> => Nonce}}
            end
    end;
prepare(Id,_,_) -> {ready,Id}.
is_system(Id,Tabs) -> lists:any(fun(D) -> maps:get(id,D)=:=Id andalso maps:get(system,D,false) end,Tabs).
%% What a system Session left on this Device, once its workers have stopped.
discard(Id) ->
    ok=swarm_device_store:erase_temporary(Id),
    gen_server:cast(swarm_device_scope:ref(?MODULE),{forget_connections,Id}),false.
blank(Id,Tabs) -> lists:any(fun(D) -> maps:get(id,D)=:=Id andalso maps:get(session,D,null)=:=null end,Tabs).
dispatch(Api,#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command) ->
    {_,I}=swarm_invitation:parse_invitation(Link),
    case swarm_join:status() of
        #{session := Session} when Session=:=map_get(<<"session">>,I) ->
            swarm_saved_sessions:link(Link),Api:request(#{<<"method">> => <<"snapshot">>});
        _ -> Api:request(maps:remove(<<"session">>,Command))
    end;
dispatch(Api,Command) -> Api:request(maps:remove(<<"session">>,Command)).
