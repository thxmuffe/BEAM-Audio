-module(ba_measurement_sources_tests).
-include_lib("eunit/include/eunit.hrl").

combined_sources_test() ->
    Source=swarm_settings:component(measurement_sources),
    ?assertEqual([<<"audio">>,<<"clock">>,<<"network">>,<<"runtime">>],Source:names()),
    ?assertEqual(swarm_measurement_sources:value(<<"network">>),Source:value(<<"network">>)),
    ?assertMatch(#{processes := _},Source:value(<<"runtime">>)),
    ?assertMatch(#{offset_policy := _},Source:value(<<"clock">>)),
    ?assertEqual(#{state => unavailable},Source:value(<<"audio">>)).

audio_source_carries_the_native_measure_helper_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),
    {ok,Graph}=swarm_local_graph:start_link(),
    true=register(ba_audio_engine,self()),
    try
        _=swarm_published_state:open(ba_audio_connection_stats),
        Measure=#{audio_app => #{buffers => 3,frames => 1440,age_ms => 10},peak => 0.0,non_zero_samples => 0},
        Worker=#{experiment => true,turns => 12,timeouts => 1,wait_limit_ms => 20.0},
        ok=swarm_published_state:publish(ba_audio_connection_stats,
            #{engine => self(),connections => [],audio => #{callbacks => 1,speakers => [],captures => [],
                measure => Measure,packet_worker => Worker}},self()),
        Audio=ba_measurement_sources:value(<<"audio">>),
        ?assertEqual(Measure,maps:get(measure,Audio)),
        ?assertEqual(Worker,maps:get(packet_worker,Audio))
    after unregister(ba_audio_engine),unlink(Graph),exit(Graph,shutdown),unlink(PubSub),exit(PubSub,shutdown) end.
