-module(swarm_device_sup).
-behaviour(supervisor).
-export([start/1,start_link/0, init/1]).

start(Reporter) ->
    case ba_local_ip:configure() of
        ok -> start_device(Reporter);
        {error,_}=Error -> Error
    end.

start_device(Reporter) ->
    %% ex_ice starts Elixir's logger, which adds primary filters that translate
    %% OTP reports and drop supervisor reports; the core's crash notices are
    %% built from those reports, so Erlang's logger keeps its own configuration.
    [logger:remove_primary_filter(F) || F <- [logger_translator,logger_process_level]],
    %% It also leaves the primary level at debug, whatever its `level` setting
    %% said: ex_ice then formats a large debug line for every failed check, up
    %% to 100 a second while a network is gone (Mac log, 2026-11-29). Info.
    ok=logger:set_primary_config(level,info),
    %% Configure the platform before restoring participation.
    swarm_device_state:configure(),
    %% The application supplies the periodic summary.
    ok=ba_trace:sink(fun ba_chat:incident/2),
    ok=ba_trace:reporter(Reporter),
    case start_link() of
        {ok,_}=Started -> Started;
        Error -> ba_trace:reset(),Error
    end.

start_link() -> supervisor:start_link({local, ba_device_sup}, ?MODULE, []).

init([]) ->
    ok=ba_session_scope:init(),
    Children=ba_settings:component(runtime_children),
    %% Later owners depend on the pg instances before them. Stop
    %% dependants first, then rebuild grants and subscriptions together.
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => ba_settings,start => {ba_settings,start_link,[]}},
          #{id => ba_permission_pg,start => {pg,start_link,[ba_permission_pg]}},
          #{id => ba_published_state,start => {pg,start_link,[ba_published_state]}},
          #{id => ba_local_graph,start => {ba_local_graph,start_link,[]}},
          #{id => ba_device_config,start => {ba_device_config,start_link,[]}},
          #{id => swarm_saved_sessions,start => {swarm_saved_sessions,start_link,[]}},
          #{id => ba_reception_sup,start => {ba_reception_sup,start_link,[]},type => supervisor,shutdown => infinity}]
         ++ maps:get(after_reception,Children,[]) ++
         [#{id => ba_join_history,start => {ba_join_history,start_link,[]}},
          #{id => ba_collection_limits,start => {ba_collection_limits,start_link,[]}},
          #{id => ba_sessions_sup,start => {ba_sessions_sup,start_link,[swarm_device_api]},type => supervisor,shutdown => infinity},
          #{id => ba_stall,start => {swarm_stall,start_link,[]}}]}}.
