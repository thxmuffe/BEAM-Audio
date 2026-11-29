%% Device-owned Session tabs. Each Session has local OTP workers and saved state;
%% identity, address book and authenticated Reception connections are shared.
-module(ba_sessions).
-behaviour(gen_server).
-export([start_link/0,request/1,forget/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
request(Command) -> gen_server:call(?MODULE,{request,Command},30000).
%% The default scope predates Session-named scopes. Clear either copy, through
%% its owner when running, so a late checkpoint cannot restore forgotten rights.
forget(Session) ->
    Scopes=lists:usort([undefined,Session|[Id || #{id := Id,session := B} <- ba_settings:get(open_sessions,[]),B=:=Session]]),
    lists:foreach(fun(Scope) ->
        in(Scope,fun() -> case ba_session_scope:whereis(ba_session) of
            undefined -> ok=ba_device_store:forget_session(Session);
            %% A scope that is closing (close_session stops it in the
            %% background) may stop during the call: forget in the store directly.
            _ -> try ok=ba_session:forget_session(Session) catch exit:_ -> ok=ba_device_store:forget_session(Session) end
        end end)
    end,Scopes),ok.
init([]) ->
    Saved=ba_settings:get(open_sessions,[#{id => <<"default">>,name => <<"Session">>,session => null}]),
    %% Tab metadata is a view, not return authority. Normalize older settings;
    %% the restored worker's snapshot supplies the current Session identity.
    Tabs=[(maps:with([id,name],Tab))#{session => maps:get(session,Tab,null)} || Tab <- Saved],
    case Tabs=:=Saved of true -> ok;false -> ok=ba_settings:put(open_sessions,Tabs) end,
    self() ! restore,{ok,#{tabs => Tabs}}.
handle_info(restore,#{tabs := Tabs}=S) ->
    [start(Id) || #{id := Id} <- Tabs,Id=/=<<"default">>],{noreply,S};
handle_info(_,S) -> {noreply,S}.
handle_cast(_,S) -> {noreply,S}.
handle_call({request,#{<<"method">> := <<"list_sessions">>}=Command},_,S) ->
    {reply,metadata(null,#{},S,Command),S};
handle_call({request,#{<<"method">> := <<"new_session">>}=Command},_,#{tabs := Tabs}=S) ->
    %% A created Session's ID names its creator, so the scope gets that same ID.
    Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Id=case maps:get(<<"create">>,Command,false) of
        true -> {Pub,_}=ba_authentication:identity(),ba_session_passport:session_id(binary:encode_hex(Pub),Nonce);
        false -> Nonce
    end,
    case start(Id) of
        ok ->
            case maps:get(<<"create">>,Command,false) of
                true ->
                    Reception=ba_session_passport:default_reception(),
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
            _=spawn(fun() -> try in(Id,fun ba_session:leave/0) catch _:_ -> ok end,stop(Id) end),
            Next=save(S#{tabs := [D || D <- Tabs,maps:get(id,D)=/=Id]}),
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
in(<<"default">>,F) -> ba_session_scope:run(undefined,F);
in(Id,F) -> ba_session_scope:run(Id,F).
start(Id) ->
    Spec=#{id => {session,Id},start => {ba_session_sup,start_link,[Id]},type => supervisor,shutdown => infinity},
    case supervisor:start_child(ba_sup,Spec) of
        {ok,_} -> ok;{error,{already_started,_}} -> ok;Error -> Error
    end.
stop(<<"default">>) -> ok;
stop(Id) -> supervisor:terminate_child(ba_sup,{session,Id}),supervisor:delete_child(ba_sup,{session,Id}),ba_session_scope:clear(Id).
save_changed(#{tabs := Tabs},#{tabs := Tabs}=S) -> S;
save_changed(_,S) -> save(S).
save(#{tabs := Tabs}=S) -> ok=ba_settings:put(open_sessions,Tabs),S.
metadata(Id,Reply,#{tabs := Tabs},Command) ->
    Base=#{<<"error">> => null,session_id => Id,sessions => Tabs,supports_sessions => true},
    maps:merge(maps:merge(Base,Reply),maps:with([<<"request_id">>],Command)).
prepare(Id,#{<<"method">> := <<"join_session">>,<<"invitation">> := Link},#{tabs := Tabs}=S) ->
    try
        {_,I}=ba_session_passport:parse_invitation(Link),Target=maps:get(<<"session">>,I),
        Existing=[maps:get(id,D) || D <- Tabs,maps:get(session,D,null)=:=Target],
        case Existing of
            [Selected|_] ->
                case Id=:=Selected of true -> {Id,S};false ->
                    case blank(Id,Tabs) of true -> stop(Id),{Selected,save(S#{tabs := [D || D <- Tabs,maps:get(id,D)=/=Id]})};
                        false -> {error,<<"Leave this Session before joining another.">>} end end;
            [] when Id=:=<<"default">>;Id=:=Target -> {Id,S};
            [] ->
                true=blank(Id,Tabs),
                Default=default_saved(Target,Tabs),
                Selected=case Default of true -> <<"default">>;false -> Target end,
                case Default of true -> ok;false -> ok=start(Selected) end,
                stop(Id),Next=save(S#{tabs := [case maps:get(id,D)=:=Id of true -> D#{id := Selected};false -> D end || D <- Tabs]}),
                {Selected,Next}
        end
    catch _:_ -> {error,<<"Invalid invitation or Session unavailable.">>} end;
%% A created Session's ID names its creator, so an empty slot takes that ID
%% before creating in it (as new_session with create does).
prepare(Id,#{<<"method">> := <<"create_session">>}=Command,#{tabs := Tabs}=S)
        when Id=/=<<"default">>,not is_map_key(<<"nonce">>,Command) ->
    case blank(Id,Tabs) of
        false -> {Id,S};
        true ->
            Nonce=binary:encode_hex(crypto:strong_rand_bytes(16)),
            {Pub,_}=ba_authentication:identity(),Target=ba_session_passport:session_id(binary:encode_hex(Pub),Nonce),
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
    {_,I}=ba_session_passport:parse_invitation(Link),
    case ba_session:status() of
        #{session := Session} when Session=:=map_get(<<"session">>,I) ->
            ba_contacts:link(Link),ba_device_api:request(#{<<"method">> => <<"snapshot">>});
        _ -> ba_device_api:request(maps:remove(<<"session">>,Command))
    end;
dispatch(Command) -> ba_device_api:request(maps:remove(<<"session">>,Command)).

default_saved(Target,Tabs) ->
    Saved=ba_device_store:load(session_connection,undefined),
    is_map(Saved) andalso maps:get(session,Saved,undefined)=:=Target andalso
        not lists:any(fun(D) -> maps:get(id,D)=:=<<"default">> end,Tabs).
