%% The gossip lanes (swarm_gossip_lane), each restarting alone.
-module(swarm_gossip_lanes_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[]).
init([]) ->
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},
         [#{id => Lane,start => {swarm_gossip_lane,start_link,[Lane,Worker]}} || {Lane,Worker,_} <- swarm_gossip_owners:lanes()]}}.
