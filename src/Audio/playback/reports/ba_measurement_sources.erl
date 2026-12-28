%% BEAM Audio adds published native counters and playback clock policy.
%% Sampling never starts the engine or reads media payloads.
-module(ba_measurement_sources).
-behaviour(swarm_measurements).
-export([names/0,value/1]).

names() -> [<<"audio">>,<<"clock">> | swarm_measurement_sources:names()].

value(<<"audio">>) ->
    case swarm_published_state:read(ba_audio_connection_stats) of
        {ok,#{observed_at_ms := At,value := #{audio := Audio}}} ->
            #{observed_at_monotonic_ms => At,age_ms => max(0,erlang:monotonic_time(millisecond)-At),
              send => maps:get(captures,Audio,[]),'receive' => maps:get(speakers,Audio,[]),
              callbacks => maps:get(callbacks,Audio,0),
              packet_worker => maps:get(packet_worker,Audio,null),
              measure => maps:get(measure,Audio,null)};
        _ -> #{state => unavailable}
    end;
value(<<"clock">>) -> ba_response_time:clock_status();
value(Name) -> swarm_measurement_sources:value(Name).
