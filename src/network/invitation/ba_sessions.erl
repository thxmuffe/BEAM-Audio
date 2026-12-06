%% Device-owned Session tabs. Each Session has local OTP workers and saved state
%% in its own scope; identity, address book and authenticated Reception
%% connections are shared. There is always at least one tab, empty until it
%% creates or joins a Session, so every command has a scope to run in.
-module(ba_sessions).
-behaviour(gen_server).
-export([start_link/0,request/1,forget/1,disconnect_all/0,remember_peer/2,forget_peer/2,connected_peers/1,tabs/0,ended/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
request(Command) -> gen_server:call(?MODULE,{request,Command},request_timeout(Command)).
request_timeout(#{<<"method">> := Method,<<"t_max_ms">> := Ms})
        when (Method=:=<<"session_devices">> orelse Method=:=<<"monitor">> orelse Method=:=<<"session_connection_graph">>),is_integer(Ms),Ms>0,Ms=<120000 -> max(30000,Ms+5000);
request_timeout(_) -> 30000.

tabs() ->
    case ba_published_state:read(ba_session_tabs) of
        {ok,#{value := Tabs}} -> Tabs;
        unknown -> []
    end.

%% Connections made by this Device during this run, across Session tab restarts.
ended(Scope) -> gen_server:cast(?MODULE,{ended,Scope}).
remember_peer(Session,Peer) -> gen_server:cast(?MODULE,{connected,Session,Peer}).
forget_peer(Session,Peer) -> gen_server:cast(?MODULE,{forget_peer,Session,Peer}).
connected_peers(Session) ->
    try [Peer || {_,Peer} <- ets:lookup(ba_connected_peers,Session)]
    catch error:badarg -> [] end.
%% Clear every scope's copy, through its owner when running, so a late
%% checkpoint cannot restore forgotten rights.
forget(Session) ->
    gen_server:cast(?MODULE,{forget_connections,Session}),
    Scopes=lists:usort([Session|[Id || #{id := Id,session := B} <- ba_settings:get(open_sessions,[]),B=:=Session]]),
    lists:foreach(fun(Scope) ->
        in(Scope,fun() -> case ba_session_scope:whereis(ba_join) of
            undefined -> ok=ba_device_store:forget_session(Session);
            %% A scope that is closing (close_session stops it in the
            %% background) may stop during the call: forget in the store directly.
            _ -> try ok=ba_join:forget_session(Session) catch exit:_ -> ok=ba_device_store:forget_session(Session) end
        end end)
    end,Scopes),ok.
%% This Device leaving every open Session (the app or CLI is quitting).
disconnect_all() ->
    [in(Id,fun() -> try ba_join:disconnect() catch exit:_ -> ok end end)
     || #{id := Id} <- ba_settings:get(open_sessions,[])],ok.
%% Tab metadata is a view, not return authority: each restored worker's
%% snapshot supplies its current Session identity.
init([]) ->
    ets:new(ba_connected_peers,[named_table,protected,bag,{read_concurrency,true}]),
    Saved=[#{id => B,name => <<"New Session">>,session => B}
           || E <- ba_settings:get(open_sessions,[]),B <- [open_id(E)],is_binary(B)],
    _=ba_published_state:open(ba_session_tabs),
    ok=ba_published_state:publish(ba_session_tabs,Saved),
    self() ! restore,{ok,#{tabs => Saved,lifecycle => #{}}}.
handle_info(restore,#{tabs := Tabs}=S) ->
    [start(Id) || #{id := Id} <- Tabs],
    [spawn(fun() -> rejoin(Id,Session) end) || #{id := Id,session := Session} <- Tabs,is_binary(Session)],
    {noreply,at_least_one(S)};
handle_info({'DOWN',Ref,process,_,Outcome},#{lifecycle := Jobs}=S) when is_map_key(Ref,Jobs) ->
    {Job,Pending}=maps:take(Ref,Jobs),
    {noreply,finish_lifecycle(Job,Outcome,S#{lifecycle := Pending})};
handle_info(_,S) -> {noreply,S}.
%% A configured Session with no checkpoint can bootstrap from a saved link.
%% Leave and Ban write an explicit undefined checkpoint to clear return intent.
%% An existing connection checkpoint is restored by ba_join.
rejoin(Id,Session) ->
    try
        unconfigured=in(Id,fun() -> ba_device_store:load(session_connection,unconfigured) end),
        #{sessions := Saved}=ba_saved_sessions:list(),
        #{link := Link}=maps:get(Session,Saved),
        true=is_binary(Link),
        request(#{<<"method">> => <<"join_session">>,<<"invitation">> => Link,<<"session">> => Id})
    catch _:_ -> ok end.
handle_cast({connected,Session,Peer},S) ->
    case lists:member(Peer,connected_peers(Session)) of
        false -> ets:insert(ba_connected_peers,{Session,Peer}),ba_published_state:notify(ba_connected_peers);
        true -> ok
    end,{noreply,S};
handle_cast({forget_peer,Session,Peer},S) ->
    ets:delete_object(ba_connected_peers,{Session,Peer}),ba_published_state:notify(ba_connected_peers),{noreply,S};
handle_cast({forget_connections,Session},S) ->
    ets:delete(ba_connected_peers,Session),ba_published_state:notify(ba_connected_peers),{noreply,S};
handle_cast({ended,Id},#{tabs := Tabs}=S) ->
    Next=[case maps:get(id,Tab) of Id -> Tab#{name := <<"New Session">>,session := null};_ -> Tab end || Tab <- Tabs],
    {noreply,save_changed(S,S#{tabs := Next})};
handle_cast(_,S) -> {noreply,S}.
handle_call({request,#{<<"method">> := <<"list_sessions">>}=Command},_,S) ->
    {reply,metadata(null,#{},S,Command),S};
handle_call({request,#{<<"method">> := <<"new_session">>}=Command},From,S) ->
    Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Create=maps:get(<<"create">>,Command,false),
    Id=case Create of
        true -> {Pub,_}=ba_authentication:identity(),ba_invitation:session_id(binary:encode_hex(Pub),Nonce);
        false -> Nonce
    end,
    Job=#{kind => new,ids => [Id],id => Id,from => From,command => Command,create => Create},
    {noreply,lifecycle(Job,fun() -> new_session(Id,Create,Nonce) end,S)};
handle_call({request,#{<<"method">> := <<"close_session">>,<<"session">> := Id}=Command},_,#{tabs := Tabs}=S) ->
    case lists:any(fun(D) -> maps:get(id,D)=:=Id end,Tabs) andalso not busy(Id,S) of
        false -> {reply,metadata(null,#{<<"error">> => <<"Unknown Session.">>},S,Command),S};
        true ->
            %% The tab goes at once; leaving and stopping its workers can take
            %% seconds, so they run outside this process (Nothing waits).
            _=spawn(fun() -> try in(Id,fun ba_join:leave/0) catch _:_ -> ok end,stop(Id) end),
            Next=at_least_one(S#{tabs := [D || D <- Tabs,maps:get(id,D)=/=Id]}),
            {reply,metadata(null,#{},Next,Command),Next}
    end;
handle_call({request,Command},From,#{tabs := Tabs}=S) ->
    Default=case Tabs of [#{id := I}|_] -> I;[] -> null end,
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
                    {noreply,lifecycle(Job,fun() -> replace_session(Id,Selected,Start) end,S)}
            end
    end;
handle_call({finished,Id,Reply,Command},_,#{tabs := Tabs}=S) ->
    Next=case maps:get(session,Reply,undefined) of
        #{state := Transition} when Transition=:=joining;Transition=:=leaving;Transition=:=ending -> S;
        #{state := idle} -> save_changed(S,S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{name := <<"New Session">>,session := null};false -> D end || D <- Tabs]});
        #{name := Name,session := Session} -> save_changed(S,S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{name := Name,session := Session};false -> D end || D <- Tabs]});
        _ -> S
    end,
    {reply,metadata(Id,Reply,Next,Command),Next};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
run(Selected,Command,From,Next) ->
    spawn(fun() ->
        Reply=try in(Selected,fun() -> dispatch(Command) end)
            catch _:_ -> #{<<"error">> => <<"Session unavailable.">>} end,
        Result=gen_server:call(?MODULE,{finished,Selected,Reply,Command},10000),
        gen_server:reply(From,Result)
    end),
    {noreply,Next}.
busy(Id,#{lifecycle := Jobs}) ->
    lists:any(fun(#{ids := Ids}) -> lists:member(Id,Ids) end,maps:values(Jobs)).
lifecycle(Job,Work,#{lifecycle := Jobs}=S) ->
    {_,Ref}=spawn_monitor(fun() -> exit({session_lifecycle,Work()}) end),
    S#{lifecycle := Jobs#{Ref => Job}}.

new_session(Id,Create,Nonce) ->
    case start(Id) of
        ok when Create ->
            Reply=try in(Id,fun() -> ba_device_api:request(#{<<"method">> => <<"create_session">>,
                <<"name">> => <<"New Session">>,<<"receptions">> => [ba_invitation:default_reception()],
                <<"nonce">> => Nonce}) end)
            catch _:_ -> #{<<"error">> => <<"Could not create Session.">>} end,
            case maps:get(<<"error">>,Reply,null) of
                null -> {ok,Reply};
                _ -> stop(Id),{error,Reply}
            end;
        ok -> {ok,#{}};
        {error,_} -> {error,#{<<"error">> => <<"Could not start Session.">>}}
    end.
replace_session(Old,Id,true) ->
    case start(Id) of ok -> stop(Old),ok;{error,_}=Error -> Error end;
replace_session(Old,_,false) -> stop(Old),ok.

finish_lifecycle(#{kind := new,id := Id,from := From,command := Command,create := Create},
                 {session_lifecycle,{ok,Reply}},#{tabs := Tabs}=S) ->
    Session=case Create of true -> Id;false -> null end,
    Next=save(S#{tabs := Tabs++[#{id => Id,name => <<"New Session">>,session => Session}]}),
    gen_server:reply(From,metadata(Id,Reply,Next,Command)),Next;
finish_lifecycle(#{kind := replace,id := Id,old := Old,start := Start,from := From,command := Command},
                 {session_lifecycle,ok},#{tabs := Tabs}=S) ->
    Replaced=case Start of
        true -> [case maps:get(id,Tab) of Old -> Tab#{id := Id};_ -> Tab end || Tab <- Tabs];
        false -> [Tab || #{id := Slot}=Tab <- Tabs,Slot=/=Old]
    end,
    {noreply,Next}=run(Id,Command,From,save(S#{tabs := Replaced})),Next;
finish_lifecycle(#{from := From,command := Command},Outcome,S) ->
    Reply=case Outcome of
        {session_lifecycle,{error,Reason}} when is_map(Reason) -> Reason;
        _ -> #{<<"error">> => <<"Could not start Session.">>}
    end,
    gen_server:reply(From,metadata(null,Reply,S,Command)),S.

in(Id,F) -> ba_session_scope:run(Id,F).
%% An empty tab, so the Device always has a scope for its commands.
at_least_one(#{tabs := []}=S) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    ok=start(Id),save(S#{tabs := [#{id => Id,name => <<"New Session">>,session => null}]});
at_least_one(S) -> save(S).
start(Id) ->
    Spec=#{id => {session,Id},start => {ba_session_sup,start_link,[Id]},type => supervisor,shutdown => infinity},
    case supervisor:start_child(ba_device_sup,Spec) of
        {ok,_} -> ok;{error,{already_started,_}} -> ok;Error -> Error
    end.
stop(Id) -> supervisor:terminate_child(ba_device_sup,{session,Id}),supervisor:delete_child(ba_device_sup,{session,Id}),ba_session_scope:clear(Id).
save_changed(#{tabs := Tabs},#{tabs := Tabs}=S) -> S;
save_changed(_,S) -> save(S).
%% open_sessions lists the IDs of the Sessions to join at start (an older file
%% holds maps with the ID under session); empty slots are not kept.
save(#{tabs := Tabs}=S) ->
    ok=ba_settings:put(open_sessions,[B || #{session := B} <- Tabs,is_binary(B)]),
    ok=ba_published_state:publish(ba_session_tabs,Tabs),S.
open_id(#{session := B}) -> B;
open_id(B) -> B.
metadata(Id,Reply,#{tabs := Tabs},Command) ->
    Base=#{<<"error">> => null,session_id => Id,sessions => Tabs,supports_sessions => true},
    maps:merge(maps:merge(Base,Reply),maps:with([<<"request_id">>],Command)).
prepare(Id,#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command,#{tabs := Tabs}=S) ->
    try
        {_,#{<<"session">> := Target,<<"receptions">> := URLs}}=ba_invitation:parse_invitation(Link),
        true=lists:member(maps:get(<<"reception">>,Command,hd(URLs)),URLs),
        false=busy(Target,S),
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
prepare(Id,#{<<"method">> := <<"create_session">>}=Command,#{tabs := Tabs})
        when not is_map_key(<<"nonce">>,Command) ->
    case blank(Id,Tabs) of
        false -> {ready,Id};
        true ->
            Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
            {Pub,_}=ba_authentication:identity(),Target=ba_invitation:session_id(binary:encode_hex(Pub),Nonce),
            {replace,Target,true,Command#{<<"nonce">> => Nonce}}
    end;
prepare(Id,_,_) -> {ready,Id}.
blank(Id,Tabs) -> lists:any(fun(D) -> maps:get(id,D)=:=Id andalso maps:get(session,D,null)=:=null end,Tabs).
dispatch(#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command) ->
    {_,I}=ba_invitation:parse_invitation(Link),
    case ba_join:status() of
        #{session := Session} when Session=:=map_get(<<"session">>,I) ->
            ba_saved_sessions:link(Link),ba_device_api:request(#{<<"method">> => <<"snapshot">>});
        _ -> ba_device_api:request(maps:remove(<<"session">>,Command))
    end;
dispatch(Command) -> ba_device_api:request(maps:remove(<<"session">>,Command)).
