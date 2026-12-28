%% Dependency ordering inside the runtime, separate from Reception connection failures.
-module(swarm_session_runtime_sup).
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link(swarm_session_scope:registration(swarm_session_runtime_sup),?MODULE,[]).
init([]) ->
    Children=swarm_settings:component(runtime_children),
    swarm_session_scope:new_table(swarm_session_state,[named_table,public,set]),
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10,auto_shutdown => any_significant},
         [#{id => swarm_session,start => {swarm_session,start_link,[]},restart => temporary,significant => true},
          %% After membership (it gives the view), before the Device's own processes (they promise).
          #{id => swarm_gossip,start => {swarm_gossip,start_link,[]}},
          %% The gossip lanes, one queue each (DESIGN 9, point 13).
          #{id => swarm_gossip_lanes_sup,start => {swarm_gossip_lanes_sup,start_link,[]},type => supervisor,shutdown => infinity}]
         ++ maps:get(after_gossip,Children,[]) ++
         [#{id => swarm_reads,start => {swarm_reads,start_link,[]}},
          #{id => swarm_device_facts,start => {swarm_device_facts,start_link,[]}},
          #{id => swarm_collection,start => {swarm_collection,start_link,[]}},
          #{id => swarm_watch,start => {swarm_watch,start_link,[]}}]
         ++ maps:get(after_watch,Children,[]) ++
         [#{id => swarm_direct_path,start => {swarm_direct_path,start_link,[]}}]
         ++ maps:get(after_paths,Children,[]) ++
         [#{id => swarm_clock_sup,start => {swarm_clock_sup,start_link,[]},type => supervisor,shutdown => infinity},
          %% Last, so nothing restarts with it: chat only keeps and shows lines.
          #{id => swarm_chat,start => {swarm_chat,start_link,[]}}]}}.
