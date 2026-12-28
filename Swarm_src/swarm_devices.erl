%% Optional host for additional Devices. The regular app needs no host.
-module(swarm_devices).
-behaviour(supervisor).
-export([start_link/0,init/1]).

start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).

init([]) ->
    %% If pg dies, discard its dependent Devices and their permission tokens.
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => swarm_devices_pg,start => {pg,start_link,[swarm_devices_pg]}}]}}.
