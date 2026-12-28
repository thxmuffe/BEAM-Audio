%% A Device context is local to the calling process. The default Device keeps
%% the application’s existing local registrations and named ETS tables.
-module(swarm_device_scope).
-export([new/2,current/0,run/2,enter/2,start_link/1,ref/1,where/1,
         new_table/2,table/1,environment/1,registry/1,groups/1,members/2,join/2,leave/2]).

new(Name,Dir) ->
    Seed=case Dir of
        false -> ba_hex:random(32);
        _ -> ok=ba_device_store:private_dir(Dir),ba_device_store:identity(Dir)
    end,
    Index=ets:new(device,[public,set,{read_concurrency,true}]),
    Env=ets:new(environment,[protected,set]),
    ets:insert(Env,[{"BA_IDENTITY_SEED",binary_to_list(Seed)},{"BA_STATE_DIR",Dir},
                    {"BA_DEVICE_NAME",unicode:characters_to_list(Name)},{"BA_DEVICE_GIVEN_NAME",""}]),
    ets:insert(Index,{environment,Env}),
    Device={device,self(),Index},
    put(?MODULE,Device),Device.

current() -> case get(?MODULE) of undefined -> default;Device -> Device end.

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

enter(default,_) -> ok;
enter({device,_,Index}=Device,Module) ->
    put(?MODULE,Device),
    ets:insert(Index,{{worker,Module},self()}),
    ok.

ref(Role) ->
    case current() of
        default -> Role;
        {device,Pid,_} when Role=:=ba_device_sup -> Pid;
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
