%% Ownership failure domain: stop all attempts before replacing their Handler.
-module(ba_session_device_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(swarm_scope:registration(?MODULE),?MODULE,[]).
init([]) ->
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},[
        %% First: the audio engine reads the delay when it starts.
        #{id => ba_session_alignment,start => {ba_session_alignment,start_link,[]}},
        #{id => ba_session_device_handler,start => {ba_session_device_handler,start_link,[]}},
        #{id => ba_session_device_worker_sup,start => {ba_session_device_worker_sup,start_link,[]},
          type => supervisor,shutdown => infinity},
        #{id => ba_audio_observer,start => {ba_audio_observer,start_link,[]}},
        #{id => ba_session_volume,start => {ba_session_volume,start_link,[]}},
        #{id => ba_update_notice,start => {ba_update_notice,start_link,[]},restart => transient},
        %% Last: calibration may restart without stopping the audio.
        #{id => ba_calibration,start => {ba_calibration,start_link,[]}}]}}.
