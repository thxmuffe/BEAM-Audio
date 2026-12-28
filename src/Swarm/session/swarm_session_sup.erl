%% Each additional Session owns its local state and supervision tree.
-module(swarm_session_sup).
-behaviour(supervisor).
-export([start_link/1,init/1]).
start_link(Id) -> supervisor:start_link(swarm_session_scope:name(Id,swarm_session_sup),?MODULE,[swarm_device_scope:current(),Id]).
init([Device,Id]) ->
    ok=swarm_device_scope:bind(Device),
    swarm_session_scope:clear(Id),swarm_session_scope:enter(Id),
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},[
        #{id => swarm_gossip_store,start => {swarm_gossip_store,start_link,[]}},
        #{id => swarm_reception,start => {swarm_reception,start_link,[]}},
        #{id => swarm_join,start => {swarm_join,start_link,[]}}
    ]}}.
