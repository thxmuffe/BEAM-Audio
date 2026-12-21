%% Own the dynamic per-Session trees separately from shared Device resources.
-module(ba_session_trees_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    ok=ba_session_scope:clear_all(),
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},[]}}.
