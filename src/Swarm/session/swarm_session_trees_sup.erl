%% Own the dynamic per-Session trees separately from shared Device resources.
-module(swarm_session_trees_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> swarm_device_scope:supervisor(?MODULE,[]).
init({Device,[]}) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    ok=swarm_session_scope:clear_all(),
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},[]}}.
