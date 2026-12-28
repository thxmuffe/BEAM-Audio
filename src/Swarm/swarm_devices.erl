%% Optional host for additional Devices. The regular app needs no host.
-module(swarm_devices).
-behaviour(supervisor).
-export([start_link/0,init/1,components/0]).

start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).

%% The host supplies networking services even when the Audio app is loaded.
components() ->
    #{runtime_children => #{},stop_before_runtime => [],device_apis => [swarm_device_state],
      device_state => swarm_device_state,measurement_sources => swarm_measurement_sources,
      network_events => swarm_network_events,
      gossip_lanes => [{ba_gossip,none,[ba_requests]},
                       {ba_chat_lane,none,[ba_chat]},
                       {ba_session_lane,none,[ba_session_records,ba_privileges]},
                       {ba_graph_lane,none,[ba_graph_gossip]}]}.

init([]) ->
    %% If pg dies, discard its dependent Devices and their permission tokens.
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => swarm_devices_pg,start => {pg,start_link,[swarm_devices_pg]}}]}}.
