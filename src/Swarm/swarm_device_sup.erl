%% One Device's workers. The host supplies process groups and owns
%% VM-wide services. Keep the default root's registered name for callers.
-module(swarm_device_sup).
-behaviour(supervisor).
-export([start_link/0,start_link/3,init/1,tree/1]).

start_link() ->
    case validate(swarm_settings:component(command_api),swarm_settings:component(device_apis),
                  swarm_settings:component(resource_policy)) of
        ok -> supervisor:start_link({local,?MODULE},swarm_devices,default);
        Error -> Error
    end.

%% supervisor:start_child/2 returns the handle as extra start information.
start_link(Name,Dir,Providers) ->
    Components=maps:merge(swarm_devices:components(),Providers),
    case validate(maps:get(command_api,Components),maps:get(device_apis,Components),maps:get(resource_policy,Components)) of
        ok -> start_scoped(Name,Dir,Components);
        Error -> Error
    end.

%% The standalone Swarm handler has no extension table.
validate(swarm_device_api,[swarm_device_state],_) -> ok;
validate(swarm_device_api,_,_) -> {error,invalid_components};
validate(Api,Providers,Policy) -> Api:validate(Providers,Policy).

start_scoped(Name,Dir,Providers) ->
    Ref=make_ref(),
    case supervisor:start_link(?MODULE,{self(),Ref,Name,Dir,Providers}) of
        {ok,Pid} -> receive {Ref,Device} -> {ok,Pid,Device} end;
        Error -> receive {Ref,_} -> ok after 0 -> ok end,Error
    end.

init({Parent,Ref,Name,Dir,Providers}) ->
    Device=swarm_device_scope:new(Name,Dir,Providers),
    Parent ! {Ref,Device},
    tree([]).

tree(Groups) ->
    Children=swarm_settings:component(runtime_children),
    Providers=swarm_settings:component(device_apis),
    %% The default Device's tree is also the VM's host: it holds the VM's workers.
    Host=case swarm_device_scope:current() of default -> swarm_devices:vm_children();_ -> [] end,
    Workers=Host++lists:append([M:children() || M <- Providers,erlang:function_exported(M,children,0)]),
    ok=swarm_session_scope:init(),
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => swarm_settings,start => {swarm_settings,start_link,[]}}]
         ++ Groups ++
         [#{id => swarm_local_graph,start => {swarm_local_graph,start_link,[]}},
          #{id => swarm_device_config,start => {swarm_device_config,start_link,[]}},
          #{id => swarm_saved_sessions,start => {swarm_saved_sessions,start_link,[]}},
          #{id => swarm_reception_sup,start => {swarm_reception_sup,start_link,[]},type => supervisor,shutdown => infinity}]
         ++ maps:get(after_reception,Children,[]) ++ Workers ++
         [#{id => swarm_join_history,start => {swarm_join_history,start_link,[]}},
          #{id => swarm_collection_limits,start => {swarm_collection_limits,start_link,[]}},
          #{id => swarm_sessions_sup,start => {swarm_sessions_sup,start_link,[swarm_settings:component(command_api)]},
            type => supervisor,shutdown => infinity},
          #{id => swarm_jobs,start => {swarm_jobs,start_link,[]}}]}}.
