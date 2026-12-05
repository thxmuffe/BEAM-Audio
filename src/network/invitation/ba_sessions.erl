%% Device-owned Session tabs. Each Session has local OTP workers and saved state
%% in its own scope; identity, address book and authenticated Reception
%% connections are shared. There is always at least one tab, empty until it
%% creates or joins a Session, so every command has a scope to run in.
-module(ba_sessions).
-behaviour(gen_server).
-export([start_link/0,request/1,forget/1,disconnect_all/0,remember_peer/2,forget_peer/2,connected_peers/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
request(Command) -> gen_server:call(?MODULE,{request,Command},request_timeout(Command)).
request_timeout(#{<<"method">> := Method,<<"t_max_ms">> := Ms})
        when (Method=:=<<"session_devices">> orelse Method=:=<<"monitor">>),is_integer(Ms),Ms>0,Ms=<120000 -> max(30000,Ms+5000);
request_timeout(_) -> 30000.

%% Connections made by this Device during this run, across Session tab restarts.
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
    self() ! restore,{ok,#{tabs => Saved}}.
handle_info(restore,#{tabs := Tabs}=S) ->
    [start(Id) || #{id := Id} <- Tabs],
    [spawn(fun() -> rejoin(Id,Session) end) || #{id := Id,session := Session} <- Tabs,is_binary(Session)],
    {noreply,at_least_one(S)};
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
    ets:insert(ba_connected_peers,{Session,Peer}),{noreply,S};
handle_cast({forget_peer,Session,Peer},S) ->
    ets:delete_object(ba_connected_peers,{Session,Peer}),{noreply,S};
handle_cast({forget_connections,Session},S) ->
    ets:delete(ba_connected_peers,Session),{noreply,S};
handle_cast(_,S) -> {noreply,S}.
handle_call({request,#{<<"method">> := <<"list_sessions">>}=Command},_,S) ->
    {reply,metadata(null,#{},S,Command),S};
handle_call({request,#{<<"method">> := <<"new_session">>}=Command},_,#{tabs := Tabs}=S) ->
    %% A created Session's ID names its creator, so the scope gets that same ID.
    Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Id=case maps:get(<<"create">>,Command,false) of
        true -> {Pub,_}=ba_authentication:identity(),ba_invitation:session_id(binary:encode_hex(Pub),Nonce);
        false -> Nonce
    end,
    case start(Id) of
        ok ->
            case maps:get(<<"create">>,Command,false) of
                true ->
                    Reception=ba_invitation:default_reception(),
                    Reply=in(Id,fun() -> ba_device_api:request(#{<<"method">> => <<"create_session">>,<<"name">> => <<"New Session">>,<<"receptions">> => [Reception],<<"nonce">> => Nonce}) end),
                    case maps:get(<<"error">>,Reply,null) of
                        null -> Next=save(S#{tabs := Tabs++[#{id => Id,name => <<"New Session">>,session => Id}]}),
                            {reply,metadata(Id,Reply,Next,Command),Next};
                        _ -> stop(Id),{reply,metadata(null,Reply,S,Command),S}
                    end;
                false -> Next=save(S#{tabs := Tabs++[#{id => Id,name => <<"New Session">>,session => null}]}),
                    {reply,metadata(Id,#{},Next,Command),Next}
            end;
        {error,_} -> {reply,metadata(null,#{<<"error">> => <<"Could not start Session.">>},S,Command),S}
    end;
handle_call({request,#{<<"method">> := <<"close_session">>,<<"session">> := Id}=Command},_,#{tabs := Tabs}=S) ->
    case lists:any(fun(D) -> maps:get(id,D)=:=Id end,Tabs) of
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
    case lists:any(fun(D) -> maps:get(id,D)=:=Id end,Tabs) of
        false -> {reply,metadata(null,#{<<"error">> => <<"No open Session.">>},S,Command),S};
        true ->
            case prepare(Id,Command,S) of
                {error,Message} -> {reply,metadata(Id,#{<<"error">> => Message},S,Command),S};
                {Selected,Next} -> run(Selected,Command,From,Next);
                {Selected,Next,Rewritten} -> run(Selected,Rewritten,From,Next)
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
save(#{tabs := Tabs}=S) -> ok=ba_settings:put(open_sessions,[B || #{session := B} <- Tabs,is_binary(B)]),S.
open_id(#{session := B}) -> B;
open_id(B) -> B.
metadata(Id,Reply,#{tabs := Tabs},Command) ->
    Base=#{<<"error">> => null,session_id => Id,sessions => Tabs,supports_sessions => true},
    maps:merge(maps:merge(Base,Reply),maps:with([<<"request_id">>],Command)).
prepare(Id,#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command,#{tabs := Tabs}=S) ->
    try
        {_,#{<<"session">> := Target,<<"receptions">> := URLs}}=ba_invitation:parse_invitation(Link),
        true=lists:member(maps:get(<<"reception">>,Command,hd(URLs)),URLs),
        Existing=[maps:get(id,D) || D <- Tabs,maps:get(session,D,null)=:=Target],
        case Existing of
            [Selected|_] ->
                case Id=:=Selected of true -> {Id,S};false ->
                    case blank(Id,Tabs) of true -> stop(Id),{Selected,save(S#{tabs := [D || D <- Tabs,maps:get(id,D)=/=Id]})};
                        false -> {error,<<"Leave this Session before joining another.">>} end end;
            [] when Id=:=Target -> {Id,S};
            [] ->
                true=blank(Id,Tabs),
                ok=start(Target),
                stop(Id),Next=save(S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{id := Target};false -> D end || D <- Tabs]}),
                {Target,Next}
        end
    catch _:_ -> {error,<<"Invalid invitation or Session unavailable.">>} end;
%% A created Session's ID names its creator, so an empty slot takes that ID
%% before creating in it (as new_session with create does).
prepare(Id,#{<<"method">> := <<"create_session">>}=Command,#{tabs := Tabs}=S)
        when not is_map_key(<<"nonce">>,Command) ->
    case blank(Id,Tabs) of
        false -> {Id,S};
        true ->
            Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
            {Pub,_}=ba_authentication:identity(),Target=ba_invitation:session_id(binary:encode_hex(Pub),Nonce),
            case start(Target) of
                ok -> stop(Id),
                    Next=save(S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{id := Target};false -> D end || D <- Tabs]}),
                    {Target,Next,Command#{<<"nonce">> => Nonce}};
                _ -> {error,<<"Could not start Session.">>}
            end
    end;
prepare(Id,_,S) -> {Id,S}.
blank(Id,Tabs) -> lists:any(fun(D) -> maps:get(id,D)=:=Id andalso maps:get(session,D,null)=:=null end,Tabs).
dispatch(#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}=Command) ->
    {_,I}=ba_invitation:parse_invitation(Link),
    case ba_join:status() of
        #{session := Session} when Session=:=map_get(<<"session">>,I) ->
            ba_saved_sessions:link(Link),ba_device_api:request(#{<<"method">> => <<"snapshot">>});
        _ -> ba_device_api:request(maps:remove(<<"session">>,Command))
    end;
dispatch(Command) -> ba_device_api:request(maps:remove(<<"session">>,Command)).
