-module(ba_machine_load_tests).
-include_lib("eunit/include/eunit.hrl").

rates_test() ->
    Before=#{at => 1000,runtime_ms => 50,processors => 4,audio_in => 0,audio_out => 500,gossip_in => 100},
    After=#{at => 3000,runtime_ms => 850,processors => 4,audio_in => 250000,audio_out => 100,gossip_in => 100,gossip_out => 9},
    %% 250 kB in 2 s is 1000 kbit/s; 800 ms of 2 s is 40 % of one of four processors.
    ?assertEqual(#{audio_in_kbps => 1000.0,gossip_in_kbps => 0.0,runtime_cpu_pct => 10.0},ba_machine_load:rates(Before,After)),
    %% Nothing to count from yet.
    ?assertEqual(#{},ba_machine_load:rates(#{},After)),
    ?assertEqual(#{},ba_machine_load:rates(After,After)).

row_test() ->
    ?assertEqual({undefined,#{at => 1}},ba_machine_load:row(undefined,#{at => 1})),
    Table=ets:new(swarm_gossip,[named_table,public,set]),
    try
        {First,Counters}=ba_machine_load:row(#{memory_pct => 60.5,audio_sent_bytes => 10,audio_received_bytes => 20},#{}),
        ?assertMatch(#{memory_pct := 60.5,runtime_mb := _},First),
        ?assertNot(is_map_key(audio_out_kbps,First)),
        timer:sleep(5),
        {Next,_}=ba_machine_load:row(#{cpu_pct => 12.0,audio_sent_bytes => 1010,audio_received_bytes => 20},Counters),
        ?assertMatch(#{cpu_pct := 12.0,audio_in_kbps := +0.0,gossip_in_kbps := +0.0,runtime_cpu_pct := _},Next),
        ?assert(map_get(audio_out_kbps,Next)>0)
    after ets:delete(Table) end.
