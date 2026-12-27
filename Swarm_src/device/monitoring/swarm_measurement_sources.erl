%% Built-in sources for a Swarm Device with no media runtime.
-module(swarm_measurement_sources).
-behaviour(swarm_measurements).
-export([names/0,value/1]).

names() -> [<<"network">>,<<"runtime">>].

value(<<"network">>) -> swarm_gossip_heard:transport_stats();
value(<<"runtime">>) ->
    #{processes => erlang:system_info(process_count),run_queue => erlang:statistics(run_queue),
      memory_bytes => erlang:memory(total)}.
