%% Device-level debug sampling. Reads existing state; never starts audio or
%% carries PCM/encoded media. New measurements can also use ba_measurements:record/2.
-module(ba_measurement_sources).
-export([names/0,sample/1]).
names() -> [<<"audio">>,<<"clock">>,<<"network">>,<<"runtime">>].
sample(Names) -> maps:from_list([{Name,read(Name)} || Name <- Names]).
read(Name) ->
    try value(Name)
    catch Class:Reason -> #{state => unavailable,error => Class,
        reason => case is_atom(Reason) of true -> Reason;false -> unavailable end} end.
value(<<"audio">>) ->
    case ba_published_state:read(ba_audio_connection_stats) of
        {ok,#{observed_at_ms := At,value := #{audio := Audio}}} ->
            #{observed_at_monotonic_ms => At,age_ms => max(0,erlang:monotonic_time(millisecond)-At),
              send => maps:get(captures,Audio,[]),'receive' => maps:get(speakers,Audio,[]),
              callbacks => maps:get(callbacks,Audio,0),
              packet_worker => maps:get(packet_worker,Audio,null),
              measure => maps:get(measure,Audio,null)};
        _ -> #{state => unavailable}
    end;
value(<<"clock">>) -> ba_response_time:clock_status();
value(<<"network">>) -> ba_gossip_heard:transport_stats();
value(<<"runtime">>) ->
    #{processes => erlang:system_info(process_count),run_queue => erlang:statistics(run_queue),
      memory_bytes => erlang:memory(total)}.
