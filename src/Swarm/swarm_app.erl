%% Standalone host. Devices are started explicitly with swarm_device:start/1.
-module(swarm_app).
-behaviour(application).
-export([start/2,stop/1]).

start(_Type,_Args) -> swarm_devices:start(shared).
stop(_State) -> ok.
