%% A Device context is local to the calling process. The default Device keeps
%% the application’s existing local registrations and named ETS tables.
-module(swarm_device_scope).
-export_type([context/0]).
-type context() :: default | {device,pid(),ets:tid()}.
-export([new/3,current/0,bind/1,run/2,enter/2,start_link/1,start_link/2,supervisor/2,ref/1,where/1,
         new_table/2,table/1,environment/1,registry/1,groups/1,members/2,join/2,leave/2]).

new(Name,Dir,Components) ->
    Seed=case Dir of
        false -> swarm_hex:random(32);
        _ -> ok=swarm_device_store:private_dir(Dir),swarm_device_store:identity(Dir)
    end,
    Index=ets:new(device,[public,set,{read_concurrency,true}]),
    Env=ets:new(environment,[protected,set]),
    ets:insert(Index,[{{component,K},V} || {K,V} <- maps:to_list(Components)]),
    ets:insert(Env,[{"BA_IDENTITY_SEED",binary_to_list(Seed)},{"BA_STATE_DIR",Dir},
                    {"BA_DEVICE_NAME",unicode:characters_to_list(Name)},{"BA_DEVICE_GIVEN_NAME",unicode:characters_to_list(Name)}]),
    ets:insert(Index,{environment,Env}),
    Device={device,self(),Index},
    put(?MODULE,Device),Device.

%% Scoped OTP children inherit the binding of their nearest ancestor which has
%% one: a supervisor between them may never have looked its own up. An
%% unregistered supervisor appears as a PID in proc_lib's ancestor list.
current() ->
    case get(?MODULE) of
        undefined ->
            Ancestors=case get('$ancestors') of L when is_list(L) -> L;_ -> [] end,
            Device=inherited(Ancestors),
            put(?MODULE,Device),Device;
        Device -> Device
    end.
inherited([P|Rest]) when is_pid(P),node(P)=:=node() ->
    case process_info(P,{dictionary,?MODULE}) of
        {_,{device,_,_}=D} -> D;
        {_,default} -> default;
        _ -> inherited(Rest)
    end;
inherited([_|Rest]) -> inherited(Rest);
inherited([]) -> default.

run(Device,Fun) ->
    Previous=put(?MODULE,Device),
    try Fun() after put(?MODULE,Previous) end.

environment(Key) ->
    case current() of
        default -> undefined;
        {device,_,Index} ->
            case ets:lookup(ets:lookup_element(Index,environment,2),Key) of
                [] -> undefined;
                [{_,Value}] -> {ok,Value}
            end
    end.

%% start_link runs in the owning supervisor, including on child restart.
start_link(Module) ->
    case current() of
        default -> gen_server:start_link({local,Module},Module,default,[]);
        Device -> gen_server:start_link(Module,Device,[])
    end.

start_link(Module,Arg) ->
    case current() of
        default -> gen_server:start_link({local,Module},Module,{default,Arg},[]);
        Device -> gen_server:start_link(Module,{Device,Arg},[])
    end.

supervisor(Module,Arg) ->
    case current() of
        default -> supervisor:start_link({local,Module},Module,{default,Arg});
        Device -> supervisor:start_link(Module,{Device,Arg})
    end.

bind(Device) -> put(?MODULE,Device),ok.

enter(default,_) -> bind(default);
enter({device,_,Index}=Device,Module) ->
    put(?MODULE,Device),
    ets:insert(Index,{{worker,Module},self()}),
    ok.

ref(Role) ->
    case current() of
        default -> Role;
        {device,Pid,_} when Role=:=swarm_device_sup -> Pid;
        {device,_,Index} -> ets:lookup_element(Index,{worker,Role},2,undefined)
    end.

where(Role) ->
    case ref(Role) of
        P when is_pid(P) -> case is_process_alive(P) of true -> P;false -> undefined end;
        undefined -> undefined;
        Name -> whereis(Name)
    end.

new_table(Name,Opts) ->
    case current() of
        default -> ets:new(Name,Opts);
        {device,_,Index} ->
            T=ets:new(Name,lists:delete(named_table,Opts)),
            ets:insert(Index,{{table,Name},T}),T
    end.

table(Name) ->
    case current() of
        default -> Name;
        {device,_,Index} -> ets:lookup_element(Index,{table,Name},2)
    end.

%% pg scopes require atoms. Use one fixed scope for additional Devices.
pg_scope(Default) ->
    case current() of default -> Default;_ -> swarm_devices_pg end.
group(Kind,Key) ->
    case current() of default -> Key;Device -> {Device,Kind,Key} end.

registry(Kind) -> whereis(pg_scope(Kind)).
members(Kind,Key) -> pg:get_local_members(pg_scope(Kind),group(Kind,Key)).
groups(Kind) ->
    Groups=pg:which_groups(pg_scope(Kind)),
    case current() of
        default -> Groups;
        Device -> [K || {D,G,K} <- Groups,D=:=Device,G=:=Kind]
    end.
join(Kind,Key) ->
    case lists:member(self(),members(Kind,Key)) of
        true -> ok;
        false -> pg:join(pg_scope(Kind),group(Kind,Key),self())
    end.
leave(Kind,Key) -> pg:leave(pg_scope(Kind),group(Kind,Key),self()).
