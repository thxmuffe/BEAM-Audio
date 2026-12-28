%% Each additional Session owns its local state and supervision tree.
-module(ba_session_sup).
-behaviour(supervisor).
-export([start_link/1,init/1]).
start_link(Id) -> supervisor:start_link(ba_session_scope:name(Id,ba_session_sup),?MODULE,[swarm_device_scope:current(),Id]).
init([Device,Id]) ->
    ok=swarm_device_scope:bind(Device),
    ba_session_scope:clear(Id),ba_session_scope:enter(Id),
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},[
        #{id => ba_gossip_store,start => {ba_gossip_store,start_link,[]}},
        #{id => ba_reception,start => {ba_reception,start_link,[]}},
        #{id => ba_join,start => {swarm_join,start_link,[]}}
    ]}}.
