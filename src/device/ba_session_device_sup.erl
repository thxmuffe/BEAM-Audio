%% Ownership failure domain: stop all attempts before replacing their Handler.
-module(ba_session_device_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(ba_session_scope:registration(?MODULE),?MODULE,[]).
init([]) ->
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},[
        #{id => ba_session_device_handler,start => {ba_session_device_handler,start_link,[]}},
        #{id => ba_session_device_worker_sup,start => {ba_session_device_worker_sup,start_link,[]},
          type => supervisor,shutdown => infinity},
        #{id => ba_audio_observer,start => {ba_audio_observer,start_link,[]}}]}}.
