-module(ba_device_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    ok=ba_session_scope:init(),
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},
         [ba_session_scope:registry(),
          #{id => ba_settings,start => {ba_settings,start_link,[]}},
          #{id => ba_permission_pg,start => {pg,start_link,[ba_permission_pg]}},
          #{id => ba_published_state,start => {pg,start_link,[ba_published_state]}},
          #{id => ba_device_config,start => {ba_device_config,start_link,[]}},
          #{id => ba_saved_sessions,start => {ba_saved_sessions,start_link,[]}},
          #{id => ba_reception_sup,start => {ba_reception_sup,start_link,[]},type => supervisor,shutdown => infinity},
          #{id => ba_sessions,start => {ba_sessions,start_link,[]}}]}}.
