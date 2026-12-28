%% Session processes use OTP names keyed by Device, local tab and role.
%% Spawn helpers preserve the Device as well as the current Session.
-module(swarm_session_scope).
-export([init/0,name/2,all/1,scopes/1,enter/1,current/0,run/2,ref/1,registration/1,whereis/1,
         new_table/2,table/1,state_directory/1,set_env/2,unset_env/1,get_env/1,get_env/2,
         spawn/1,spawn_monitor/1,spawn_link_monitor/1,clear/1,clear_all/0]).
-define(TABLE,swarm_device_scope:table(swarm_session_registry)).
init() -> swarm_device_scope:new_table(swarm_session_registry,[named_table,public,set,{read_concurrency,true}]),ok.

%% Preserve registered names for the existing application.
owner() ->
    case swarm_device_scope:current() of default -> node();Device -> {node(),Device} end.
name(Scope,Role) -> {global,{swarm_session,owner(),Scope,Role}}.
all(Role) -> [Pid || Scope <- scopes(Role),{global,Key} <- [name(Scope,Role)],
                     Pid <- [global:whereis_name(Key)],is_pid(Pid)].
scopes(Role) ->
    Owner=owner(),
    [Scope || {swarm_session,D,Scope,R} <- global:registered_names(),D=:=Owner,R=:=Role].

enter(Scope) -> put(swarm_session_scope,Scope),ets:insert(?TABLE,{{process,self()},Scope}),ok.
current() ->
    case get(swarm_session_scope) of
        no_session -> undefined;
        undefined ->
            Ancestors=case get('$ancestors') of L when is_list(L) -> L;_ -> [] end,
            find(Ancestors);
        Scope -> Scope
    end.
find([]) -> undefined;
find([P|Rest]) ->
    try ets:lookup(?TABLE,{process,ancestor(P)}) of
        [{_,Scope}] -> put(swarm_session_scope,Scope),Scope;
        _ -> find(Rest)
    catch error:badarg -> find(Rest) end.
ancestor(Name) when is_atom(Name) -> erlang:whereis(Name);
ancestor(Pid) -> Pid.
%% Explicitly clearing the Session must also suppress ancestor lookup.
run(undefined,F) -> run(no_session,F);
run(Scope,F) -> Old=get(swarm_session_scope),put(swarm_session_scope,Scope),
    try F() after put(swarm_session_scope,Old) end.
%% Standalone workers without a Session use their local name.
ref(Role) -> case current() of undefined -> Role;Scope -> name(Scope,Role) end.
registration(Role) -> case ref(Role) of Role -> {local,Role};Ref -> Ref end.
whereis(Role) ->
    case ref(Role) of
        {global,Key} -> global:whereis_name(Key);
        Role -> erlang:whereis(Role)
    end.
new_table(Name,Options) ->
    case current() of
        undefined -> ets:new(Name,Options);
        Scope -> Tid=ets:new(Name,lists:delete(named_table,Options)),
                 ets:insert(?TABLE,{{table,Scope,Name},Tid}),Tid
    end.
table(Name) -> case current() of undefined -> Name;Scope ->
    case ets:lookup(?TABLE,{table,Scope,Name}) of [{_,Tid}] -> Tid;[] -> undefined end end.
state_directory(Name) ->
    case {swarm_settings:env("BA_STATE_DIR"),current(),Name} of
        {false,_,_} -> false;
        {Root,undefined,_} -> Root;
        {Root,Scope,_} -> filename:join([Root,"sessions",binary_to_list(Scope)])
    end.
set_env(Key,Value) -> case current() of undefined -> application:set_env(ba_device,Key,Value);
    Scope -> ets:insert(?TABLE,{{env,Scope,Key},Value}),ok end.
unset_env(Key) -> case current() of undefined -> application:unset_env(ba_device,Key);
    Scope -> ets:delete(?TABLE,{env,Scope,Key}),ok end.
get_env(Key) -> case current() of undefined -> swarm_settings:app(Key);Scope ->
    case ets:lookup(?TABLE,{env,Scope,Key}) of [{_,V}] -> {ok,V};[] -> swarm_settings:app(Key) end end.
get_env(Key,Default) -> case get_env(Key) of {ok,V} -> V;undefined -> Default end.
spawn(F) -> erlang:spawn(scoped(F)).
spawn_monitor(F) -> erlang:spawn_monitor(scoped(F)).
spawn_link_monitor(F) -> spawn_opt(scoped(F),[link,monitor]).
scoped(F) ->
    Device=swarm_device_scope:current(),Scope=current(),
    fun() -> swarm_device_scope:run(Device,fun() -> run(Scope,F) end) end.
clear(Scope) -> ets:match_delete(?TABLE,{{table,Scope,'_'},'_'}),
    ets:match_delete(?TABLE,{{env,Scope,'_'},'_'}),ets:match_delete(?TABLE,{{process,'_'},Scope}),ok.
%% Only while the complete Session tree group is down. Identity and Device
%% configuration are not stored here; these are ephemeral scoped bindings.
clear_all() -> ets:delete_all_objects(?TABLE),ok.
