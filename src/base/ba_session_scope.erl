%% Local Session namespaces. Device identity, contacts and Reception sockets stay shared.
%% A scoped process is named {Scope, Name} in one local Registry (Elixir's,
%% started by ba_device_sup), which drops the name when the process exits.
-module(ba_session_scope).
-export([init/0,registry/0,name/2,all/1,enter/1,current/0,run/2,ref/1,registration/1,whereis/1,
         new_table/2,table/1,state_directory/1,set_env/2,unset_env/1,get_env/1,get_env/2,
         spawn/1,spawn_monitor/1,spawn_link_monitor/1,clear/1,clear_all/0]).
-define(TABLE,ba_session_registry).
-define(REGISTRY,ba_registry).
init() -> ets:new(?TABLE,[named_table,public,set,{read_concurrency,true}]),ok.
%% The child spec of the one Registry, for ba_device_sup.
registry() -> #{id => ?REGISTRY,start => {'Elixir.Registry',start_link,[[{keys,unique},{name,?REGISTRY}]]},
                type => supervisor,shutdown => infinity}.
%% The name of process Name in Scope.
name(Scope,N) -> {via,'Elixir.Registry',{?REGISTRY,{Scope,N}}}.
%% The process named Name in every scope; none while no Registry runs (no
%% ba_device_sup, so no scope either).
all(N) ->
    case erlang:whereis(?REGISTRY) of
        undefined -> [];
        _ -> 'Elixir.Registry':select(?REGISTRY,[{{{'_',N},'$1','_'},[],['$1']}])
    end.
enter(Scope) -> put(ba_session_scope,Scope),ets:insert(?TABLE,{{process,self()},Scope}),ok.
current() ->
    case get(ba_session_scope) of
        undefined ->
            Ancestors=case get('$ancestors') of L when is_list(L) -> L;_ -> [] end,
            find(Ancestors);
        Scope -> Scope
    end.
find([]) -> undefined;
find([P|Rest]) ->
    try ets:lookup(?TABLE,{process,ancestor(P)}) of
        [{_,Scope}] -> put(ba_session_scope,Scope),Scope;
        _ -> find(Rest)
    catch error:badarg -> find(Rest) end.
ancestor(Name) when is_atom(Name) -> erlang:whereis(Name);
ancestor(Pid) -> Pid.
run(Scope,F) -> Old=get(ba_session_scope),put(ba_session_scope,Scope),
    try F() after put(ba_session_scope,Old) end.
shared(N) -> lists:member(N,[ba_local_graph,ba_permission_pg,ba_device_config,ba_saved_sessions,ba_reception_sup,ba_sessions,
                            ba_sessions_sup,ba_session_trees_sup,ba_registry_watch,
                            ba_cli_device,ba_device_web_sup,ba_device_web]).
scoped(N) when is_atom(N) -> lists:prefix("ba_",atom_to_list(N)) andalso not shared(N);
scoped(_) -> false.
ref(N) -> case {current(),scoped(N)} of {undefined,_} -> N;{_,false} -> N;
    {Scope,true} -> name(Scope,N) end.
registration(N) -> case ref(N) of N -> {local,N};R -> R end.
whereis(N) ->
    case {ref(N),erlang:whereis(?REGISTRY)} of
        {{via,_,_},undefined} -> undefined;
        {{via,M,Key},_} -> M:whereis_name(Key);
        {Other,_} -> erlang:whereis(Other)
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
    case {ba_settings:env("BA_STATE_DIR"),current(),Name} of
        {false,_,_} -> false;
        {Root,undefined,_} -> Root;
        {Root,Scope,_} -> filename:join([Root,"sessions",binary_to_list(Scope)])
    end.
set_env(Key,Value) -> case current() of undefined -> application:set_env(ba_device,Key,Value);
    Scope -> ets:insert(?TABLE,{{env,Scope,Key},Value}),ok end.
unset_env(Key) -> case current() of undefined -> application:unset_env(ba_device,Key);
    Scope -> ets:delete(?TABLE,{env,Scope,Key}),ok end.
get_env(Key) -> case current() of undefined -> ba_settings:app(Key);Scope ->
    case ets:lookup(?TABLE,{env,Scope,Key}) of [{_,V}] -> {ok,V};[] -> ba_settings:app(Key) end end.
get_env(Key,Default) -> case get_env(Key) of {ok,V} -> V;undefined -> Default end.
spawn(F) -> Scope=current(),erlang:spawn(fun() -> run(Scope,F) end).
spawn_monitor(F) -> Scope=current(),erlang:spawn_monitor(fun() -> run(Scope,F) end).
spawn_link_monitor(F) -> Scope=current(),spawn_opt(fun() -> run(Scope,F) end,[link,monitor]).
clear(Scope) -> ets:match_delete(?TABLE,{{table,Scope,'_'},'_'}),
    ets:match_delete(?TABLE,{{env,Scope,'_'},'_'}),ets:match_delete(?TABLE,{{process,'_'},Scope}),ok.
%% Only while the complete Session tree group is down. Identity and Device
%% configuration are not stored here; these are ephemeral scoped bindings.
clear_all() -> ets:delete_all_objects(?TABLE),ok.
