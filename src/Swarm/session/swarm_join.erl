%% One active Session per local Session scope. Ownership survives leaving or app shutdown.
-module(swarm_join).
%% Keep the registered name used by scoped callers and process monitors.
-define(SERVER,swarm_join).
-behaviour(gen_server).
-export([start_link/0,create/3,join/1,join/2,start/1,status/0,connection/0,disconnect/0,remember/2,leave/0,ended/1,broadcast/0,broadcast/1,off_air/0,broadcast_token/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
-export([disconnect/1,forget_session/1,forget_local/1,published/0]).
start_link() -> gen_server:start_link(swarm_session_scope:registration(?SERVER),?MODULE,[],[]).
%% A scoped Session's ID is derived from this Device's key and the scope's nonce.
create(Name,Receptions,Nonce) ->
    Config=case Nonce of undefined -> #{mode => create,name => Name,receptions => Receptions};
        _ -> #{mode => create,name => Name,receptions => Receptions,nonce => Nonce} end,
    start(case swarm_session_scope:current() of undefined -> Config;Id -> Config#{session => Id} end).
join(Link) -> join(Link,undefined).
join(Link,undefined) -> start(#{mode => join,invitation => Link});
join(Link,Reception) -> start(#{mode => join,invitation => Link,reception => Reception}).
start(Config) -> gen_server:call(swarm_session_scope:ref(?SERVER),{start,Config},15000).
broadcast_token() -> gen_server:call(swarm_session_scope:ref(?SERVER),broadcast_token).
broadcast() -> gen_server:call(swarm_session_scope:ref(?SERVER),broadcast).
%% On air is the Device's wish, like its microphone and speaker: it applies to every
%% Session that is on, and one turned on later follows. Each still needs its own right.
broadcast(B) when is_boolean(B) ->
    ok=gen_server:call(swarm_session_scope:ref(?SERVER),{broadcast,B}),
    [gen_server:cast(swarm_session_scope:name(Scope,?SERVER),{broadcast,B})
     || Scope <- swarm_session_scope:scopes(?SERVER),Scope=/=swarm_session_scope:current()],ok.
wanted_elsewhere() ->
    lists:any(fun(Scope) -> swarm_session_scope:run(Scope,fun() ->
        swarm_published_state:get(swarm_join_state,[broadcast],false) end) end,
        swarm_session_scope:scopes(?SERVER)--[swarm_session_scope:current()]).
%% The on-air right was taken or refused (swarm_privileges): stop wanting to be on
%% air, instead of waiting for the right and going on air again when it returns.
off_air() -> gen_server:cast(swarm_session_scope:ref(?SERVER),off_air).
status() -> gen_server:call(swarm_session_scope:ref(?SERVER),status).
connection() -> gen_server:call(swarm_session_scope:ref(?SERVER),connection).
disconnect() -> gen_server:call(swarm_session_scope:ref(?SERVER),disconnect,15000).
disconnect(Id) -> gen_server:call(swarm_session_scope:name(Id,?SERVER),disconnect,15000).
remember(Pid,Saved) -> gen_server:cast(swarm_session_scope:ref(?SERVER),{remember,Pid,Saved}).
leave() -> gen_server:call(swarm_session_scope:ref(?SERVER),leave,15000).
forget_session(Session) -> gen_server:call(swarm_session_scope:ref(?SERVER),{forget_session,Session},15000).
%% What this Device keeps for a Session: its saved link and privilege policy
%% (swarm_device_store), and its own records for it (swarm_gossip_store).
forget_local(Session) -> ok=swarm_device_store:forget_session(Session),ok=swarm_gossip_store:forget(Session).
ended(Membership) -> gen_server:cast(swarm_session_scope:ref(?SERVER),{ended,Membership}).
init([]) ->
    %% Load the record schema's atoms before binary_to_term(...,[safe]).
    {module,swarm_session}=code:ensure_loaded(swarm_session),
    Saved=swarm_device_store:load(session_connection,undefined),
    self() ! cleanup,
    _=swarm_published_state:open(swarm_join_state),
    Initial=#{state => idle,remembered => Saved,connection_state => idle},
    case Saved of
        #{config := #{mode := join},session := Session} ->
            case swarm_saved_sessions:forgotten(Session) of
                true -> publish(Initial);
                false -> publish(Initial#{state := starting})
            end;
        _ -> publish(Initial)
    end,
    {ok,Initial}.

handle_call(Request,From,S) -> publish_result(S,on_call(Request,From,S)).
handle_cast(Request,S) -> publish_result(S,on_cast(Request,S)).
handle_info(Message,S) -> publish_result(S,on_info(Message,S)).
publish_result(Old,{reply,_,Next}=Result) when Old=/=Next -> publish_transition(Old,Next),Result;
publish_result(Old,{noreply,Next}=Result) when Old=/=Next -> publish_transition(Old,Next),Result;
publish_result(_,Result) -> Result.

publish_transition(#{state := active},#{state := idle}=Next) ->
    [swarm_sessions:ended(Scope) || not maps:get(returning,Next,false),Scope <- [swarm_session_scope:current()],is_binary(Scope)],
    publish(Next);
publish_transition(_,Next) -> publish(Next).

publish(S) ->
    View=maps:merge(connection_details(S),maps:with([state,connection_state,broadcast],S)),
    ok=swarm_published_state:publish(swarm_join_state,View),S.

%% Published before the audio worker is told: it reads the published value.
set_broadcast(B,S) ->
    Next=publish(S#{broadcast => B,broadcast_token => make_ref()}),
    swarm_published_state:notify(audio_changed),Next.

connection_details(#{remembered := Saved}) when is_map(Saved) ->
    Owner=owner_id(Saved),
    (maps:with([name,session],Saved))#{owner => Owner,owner_name => maps:get(owner_name,Saved,owner_fallback(Owner))};
connection_details(_) -> #{}.

published() ->
    Join=swarm_published_state:get(swarm_join_state,[],#{state => idle}),
    Session=case maps:get(state,Join) of
        active -> swarm_session:published_status();
        starting -> (maps:with([session,name],Join))#{state => joining};
        leaving -> maps:merge(swarm_session:published_status(),#{state => leaving});
        idle -> #{state => idle}
    end,
    #{session => Session,connection => connection_projection(Join,Session),broadcast => maps:get(broadcast,Join,false)}.
on_call(broadcast_token,_,S) -> {reply,case maps:get(broadcast,S,false) of true -> {ok,maps:get(broadcast_token,S)};false -> {error,consent_required} end,S};
on_call(broadcast,_,S) -> {reply,maps:get(broadcast,S,false),S};
on_call({broadcast,B},_,S) -> {reply,ok,set_broadcast(B,S)};
on_call(status,_,#{state := idle}=S) -> {reply,#{state => idle},S};
on_call(status,_,S) ->
    View = membership_status(),
    {reply,View,S};
on_call(connection,_,S) -> {reply,connection_view(S),S};
on_call({start,Input},_,#{state := idle}=S) ->
    Config=Input,
    case valid(Config) of
        false -> {reply,{error,invalid_session_config},S};
        true ->
            swarm_join_history:started(maps:get(mode,Config)),
            Saved=description(Config),
            ok=swarm_device_store:save(session_connection,Saved),
            {Result,Next}=activate(Config,S#{remembered := Saved}),
            {reply,Result,Next}
    end;
on_call({start,_},_,S) -> {reply,{error,already_in_session},S};
on_call(leave,_,#{state := active}=S) ->
    %% Privileges are kept in every case (swarm_session's saved policy);
    %% only a grant holder also keeps the intent to return on next start.
    case lists:member(<<"grant">>,maps:get(privileges,swarm_session:status(),[])) of
        true -> {reply,ok,stop(S)};
        false -> {reply,ok,forget(stop(S))}
    end;
on_call(leave,_,#{remembered := Saved}=S) ->
    case holds_grant(Saved) of
        true -> {reply,ok,stop(S)};
        false -> {reply,ok,forget(stop(S))}
    end;
on_call(disconnect,_,S) ->
    %% App/transport closure keeps the intent to return: the Session stays among the
    %% Sessions to open at the next start (open_sessions).
    {reply,ok,(stop(S,disconnect))#{returning => true}};
on_call({forget_session,Session},_,S) ->
    Next=case maps:get(remembered,S,undefined) of
        #{session := Session} -> forget(stop(S));
        _ -> S
    end,
    ok=forget_local(Session),{reply,ok,Next};
on_call(_,_,S) -> {reply,{error,no_active_session},S}.
on_cast({peer_name,Peer,Name},#{remembered := Saved}=S) when is_map(Saved),is_binary(Name) ->
    case owner_id(Saved)=:=Peer andalso maps:get(owner_name,Saved,undefined)=/=Name of
        true -> Next=Saved#{owner_name => Name},ok=swarm_device_store:save(session_connection,Next),
            {noreply,S#{remembered := Next}};
        false -> {noreply,S}
    end;
on_cast({broadcast,B},#{state := active}=S) -> {noreply,set_broadcast(B,S)};
on_cast(off_air,#{broadcast := true}=S) -> {noreply,set_broadcast(false,S)};
on_cast({ended,Membership},#{membership := Membership}=S) -> {noreply,ended_session(S)};
%% Returning to a Session is joining it again with its permanent link.
on_cast({remember,Membership,Saved},#{membership := Membership}=S) ->
    Previous=maps:get(remembered,S,undefined),
    Named=case is_map(Previous) andalso owner_id(Previous)=:=owner_id(Saved) of
        true -> maps:merge(maps:with([owner_name],Previous),Saved);
        false -> Saved
    end,
    ok=swarm_device_store:save(session_connection,Named),
    {noreply,S#{remembered := Named}};
on_cast(_,S) -> {noreply,S}.
on_info(cleanup,S) ->
    %% Recreate local workers before restoring saved participation or ownership.
    swarm_session_scope:unset_env(session_membership),
    restore_saved(stop(S));
on_info({'DOWN',Ref,process,_,_},#{monitor := Ref}=S) -> {noreply,stop(S,runtime_down)};
on_info(_,S) -> {noreply,S}.
restore_saved(#{remembered := #{config := Config}=Saved}=S) ->
    case swarm_saved_sessions:forgotten(maps:get(session,Saved,undefined)) of
        true -> {noreply,forget(S)};
        false -> restore(Config,S)
    end;
restore_saved(S) -> {noreply,S}.
restore(Config,S) ->
    case maps:get(mode,Config) of
        create -> {noreply,S#{connection_state := failed}};
        _ -> case valid(Config) of
            true -> swarm_join_history:started(restore),{_,Next}=activate(Config,S),{noreply,Next};
            false -> {noreply,S#{connection_state := failed}}
        end
    end.
stop(S) -> stop(S,leave).
stop(S,Reason) ->
    case maps:get(state,S) of
        active -> swarm_join_history:ended(Reason),publish(S#{state := leaving});
        _ -> ok
    end,
    case maps:find(monitor,S) of {ok,Ref} -> demonitor(Ref,[flush]);error -> ok end,
    %% Hand the departure promise to the direct paths before stopping them.
    case swarm_session_scope:whereis(swarm_gossip) of
        undefined -> ok;
        _ -> try swarm_gossip:observe_now(self,<<"here">>,false) catch exit:_ -> ok end
    end,
    %% Application workers that need the runtime during shutdown go first.
    lists:foreach(fun({Parent,Child}) ->
        case swarm_session_scope:whereis(Parent) of
            undefined -> ok;
            Pid -> try supervisor:terminate_child(Pid,Child) catch exit:_ -> ok end
        end
    end,swarm_settings:component(stop_before_runtime)),
    supervisor:terminate_child(swarm_session_scope:ref(swarm_session_sup),swarm_session_runtime_sup),
    supervisor:delete_child(swarm_session_scope:ref(swarm_session_sup),swarm_session_runtime_sup),
    _=try swarm_gossip_store:flush() catch exit:_ -> ok end,
    swarm_reception:reset(),(maps:with([remembered],S))#{state => idle,connection_state => unavailable}.
activate(Config,S) ->
    publish(S#{state := starting}),
    swarm_session_scope:set_env(session_membership,Config),
    Result=supervisor:start_child(swarm_session_scope:ref(swarm_session_sup),#{id => swarm_session_runtime_sup,
        start => {swarm_session_runtime_sup,start_link,[]},restart => temporary,
        type => supervisor,shutdown => infinity}),
    swarm_session_scope:unset_env(session_membership),
    case Result of
        {ok,Pid} -> {ok,set_broadcast(wanted_elsewhere(),S#{state := active,pid => Pid,monitor => monitor(process,Pid),
            membership => swarm_session_scope:whereis(swarm_session),connection_state := rejoining})};
        {error,_} -> swarm_join_history:ended(failed),swarm_reception:reset(),
            {{error,session_start_failed},S#{connection_state := failed}}
    end.
forget(S) -> ok=swarm_device_store:save(session_connection,undefined),
    S#{remembered := undefined,connection_state := idle}.
%% Being banned clears saved return intent: the return link and that Session's
%% saved privilege policy (Leave keeps the policy so a Device can return).
ended_session(S) ->
    Session=try maps:get(session,swarm_session:status(),undefined) catch _:_ -> undefined end,
    Next=forget(stop(S,ended)),
    case is_binary(Session) of true -> ok=forget_local(Session);false -> ok end,
    Next.
description(#{mode := create,name := Name}=C) -> #{name => Name,config => C};
description(#{mode := join,invitation := Link}=C) ->
    {_,I}=swarm_invitation:parse_invitation(Link),
    #{name => maps:get(<<"name">>,I),session => maps:get(<<"session">>,I),config => C}.
connection_view(S) ->
    Session=case maps:get(state,S) of active -> membership_status();_ -> #{} end,
    connection_projection(maps:merge(connection_details(S),S),Session).

connection_projection(#{owner := Owner,owner_name := Label}=Join,Session) ->
    {State,Discovery}=case maps:get(state,Join) of
        active -> case Session of
            #{state := End} when End=:=ended;End=:=ending -> {unavailable,undefined};
            #{state := authorized,neighbour_discovery := D} -> {joined,D};
            _ -> {rejoining,undefined}
        end;
        starting -> {rejoining,undefined};
        leaving -> {leaving,undefined};
        idle -> {maps:get(connection_state,Join),undefined}
    end,
    Message=case {State,Discovery} of
        {joined,searching} -> <<"Looking for neighbours…"/utf8>>;
        {joined,no_neighbours} -> <<"No neighbour reached">>;
        {joined,connected} -> <<"Connected">>;
        {rejoining,_} -> <<"Rejoining Session…"/utf8>>;
        {unavailable,_} -> <<"Could not reconnect to ",Label/binary,". That Device is unavailable or the Session has ended.">>;
        {failed,_} -> <<"Could not restore the saved connection. Paste its invitation to join or start a fresh gathering.">>;
        {leaving,_} -> <<"Leaving Session…"/utf8>>;
        {idle,_} -> <<"Previous Session remembered">>
    end,
    (maps:with([name,session],Join))#{state => State,message => Message,owner => Owner,owner_name => Label};
connection_projection(_,_) -> #{state => idle}.
owner_id(#{config := #{invitation := Link}}) ->
    try {_,I}=swarm_invitation:parse_invitation(Link),maps:get(<<"authority">>,I) catch _:_ -> <<>> end;
owner_id(_) -> <<>>.
%% Whether this Device holds grant in the remembered Session, by its saved
%% privileges; never saved, the creator holds every privilege.
holds_grant(#{session := Session}=Saved) ->
    Id=swarm_authentication:device_id(),
    try maps:get(Session,swarm_device_store:load(held_privileges,#{})) of
        #{held := Held} -> swarm_privileges:has(grant,Held);
        _ -> Id=:=owner_id(Saved)
    catch _:_ -> false end;
holds_grant(_) -> false.
owner_fallback(<<>>) -> <<"the hosting Device">>;
owner_fallback(Id) -> <<"Device ",(binary:part(Id,0,min(12,byte_size(Id))))/binary>>.
membership_status() ->
    try swarm_session:status() catch exit:_ -> #{state => ending} end.
valid(#{mode := create,name := Name,receptions := Receptions}) ->
    try true = is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128,
        true = is_list(unicode:characters_to_list(Name)),ok = swarm_invitation:urls(Receptions),true
    catch _:_ -> false end;
valid(#{mode := join,invitation := Link}=Config) ->
    try {_,#{<<"receptions">> := URLs}}=swarm_invitation:parse_invitation(Link),
        lists:member(maps:get(reception,Config,hd(URLs)),URLs)
    catch _:_ -> false end;
valid(_) -> false.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([state],S);(log,_) -> [];(_,_) -> redacted end,Status).
