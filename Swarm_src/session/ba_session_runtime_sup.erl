%% Dependency ordering inside the runtime, separate from Reception connection failures.
-module(ba_session_runtime_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(ba_session_scope:registration(?MODULE),?MODULE,[]).
init([]) ->
    ba_session_scope:new_table(ba_session_state,[named_table,public,set]),
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10,auto_shutdown => any_significant},
         [#{id => ba_session,start => {ba_session,start_link,[]},restart => temporary,significant => true},
          %% After membership (it gives the view), before the Device's own processes (they promise).
          #{id => ba_gossip,start => {ba_gossip,start_link,[]}},
          %% The gossip lanes, one queue each (DESIGN 9, point 13).
          #{id => ba_gossip_lanes_sup,start => {ba_gossip_lanes_sup,start_link,[]},type => supervisor,shutdown => infinity},
          #{id => ba_session_device_sup,start => {ba_session_device_sup,start_link,[]},type => supervisor,shutdown => infinity},
          #{id => swarm_reads,start => {swarm_reads,start_link,[]}},
          #{id => ba_device_facts,start => {ba_device_facts,start_link,[]}},
          #{id => swarm_collection,start => {swarm_collection,start_link,[]}},
          #{id => swarm_watch,start => {swarm_watch,start_link,[]}},
          #{id => ba_delay_watch,start => {ba_delay_watch,start_link,[]}},
          #{id => swarm_direct_path,start => {swarm_direct_path,start_link,[]}},
          #{id => ba_playback_control,start => {ba_playback_control,start_link,[]}},
          #{id => ba_response_time,start => {ba_response_time,start_link,[]}},
          #{id => ba_rating,start => {ba_rating,start_link,[]}},
          #{id => ba_clock_sup,start => {ba_clock_sup,start_link,[]},type => supervisor,shutdown => infinity},
          %% Last, so nothing restarts with it: chat only keeps and shows lines.
          #{id => ba_chat,start => {ba_chat,start_link,[]}}]}}.
