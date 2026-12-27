-module(ba_device_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    ok=ba_session_scope:init(),
    %% Later owners depend on the pg instances before them. Stop
    %% dependants first, then rebuild grants and subscriptions together.
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => ba_settings,start => {ba_settings,start_link,[]}},
          #{id => ba_permission_pg,start => {pg,start_link,[ba_permission_pg]}},
          #{id => ba_published_state,start => {pg,start_link,[ba_published_state]}},
          #{id => ba_local_graph,start => {ba_local_graph,start_link,[]}},
          #{id => ba_device_config,start => {ba_device_config,start_link,[]}},
          #{id => swarm_saved_sessions,start => {swarm_saved_sessions,start_link,[]}},
          #{id => ba_reception_sup,start => {ba_reception_sup,start_link,[]},type => supervisor,shutdown => infinity},
          #{id => ba_audio_device,start => {ba_audio_device,start_link,[]}},
          #{id => ba_join_history,start => {ba_join_history,start_link,[]}},
          #{id => ba_collection_limits,start => {ba_collection_limits,start_link,[]}},
          #{id => ba_sessions_sup,start => {ba_sessions_sup,start_link,[swarm_device_api]},type => supervisor,shutdown => infinity},
          #{id => ba_stall,start => {ba_stall,start_link,[]}}]}}.
