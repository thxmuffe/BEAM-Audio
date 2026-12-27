-module(ba_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    case ba_local_ip:configure() of
        ok -> start_device();
        {error,_}=Error -> Error
    end.

start_device() ->
    %% ex_ice starts Elixir's logger, which adds primary filters that translate
    %% OTP reports and drop supervisor reports; the core's crash notices are
    %% built from those reports, so Erlang's logger keeps its own configuration.
    [logger:remove_primary_filter(F) || F <- [logger_translator,logger_process_level]],
    %% It also leaves the primary level at debug, whatever its `level` setting
    %% said: ex_ice then formats a large debug line for every failed check, up
    %% to 100 a second while a network is gone (Mac log, 2026-11-29). Info.
    ok=logger:set_primary_config(level,info),
    %% Configure the platform before starting any restore/audio owners.
    swarm_device_state:configure(),
    %% Incidents go to the measurements and the Session chat; audio writes
    %% the periodic summary.
    ok=ba_trace:sink(fun ba_chat:incident/2),
    ok=ba_trace:reporter(fun ba_audio_trace:report/4),
    ba_device_sup:start_link().
stop(_State) -> ok.
