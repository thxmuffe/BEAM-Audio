-module(ba_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    swarm_device_sup:start(fun ba_audio_trace:report/4).

stop(_State) -> swarm_trace:reset().
