%% The gossip lanes (ba_gossip_lane), each restarting alone.
-module(ba_gossip_lanes_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(ba_session_scope:registration(?MODULE),?MODULE,[]).
init([]) ->
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},
         [#{id => Lane,start => {ba_gossip_lane,start_link,[Lane,Worker]}} || {Lane,Worker,_} <- ba_gossip_owners:lanes()]}}.
