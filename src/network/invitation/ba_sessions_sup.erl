%% Local tab owner and neighbour/gossip trees form one failure domain. Recreate trees
%% from saved Session IDs, never from stale dynamic child specifications.
-module(ba_sessions_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    {ok,{#{strategy => one_for_all,intensity => 5,period => 10},[
        #{id => ba_session_trees_sup,start => {ba_session_trees_sup,start_link,[]},
          type => supervisor,shutdown => infinity},
        #{id => ba_sessions,start => {ba_sessions,start_link,[]}}
    ]}}.
