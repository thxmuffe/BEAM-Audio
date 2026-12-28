%% Local tab owner and neighbour/gossip trees form one failure domain. Recreate trees
%% from saved Session IDs, never from stale dynamic child specifications.
-module(swarm_sessions_sup).
-behaviour(supervisor).
-export([start_link/1,init/1]).
%% Api answers the commands run in a Session tab (swarm_sessions).
start_link(Api) -> swarm_device_scope:supervisor(?MODULE,Api).
init({Device,Api}) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    {ok,{#{strategy => one_for_all,intensity => 5,period => 10},[
        #{id => swarm_session_trees_sup,start => {swarm_session_trees_sup,start_link,[]},
          type => supervisor,shutdown => infinity},
        #{id => swarm_sessions,start => {swarm_sessions,start_link,[Api]}}
    ]}}.
