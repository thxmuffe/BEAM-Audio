-module(ba_cli_statistics_tests).
-include_lib("eunit/include/eunit.hrl").

sums_every_devices_receiving_counters_test() ->
    Speaker=fun(P,Lost,Sw) -> #{<<"packets">> => P,<<"missing_frames">> => Lost,<<"primary_changes">> => Sw} end,
    Graph=#{<<"names">> => #{<<"a">> => <<"One">>,<<"b">> => <<"Two">>,<<"c">> => <<"Three">>},
            <<"devices">> => #{<<"a">> => #{<<"audio">> => #{<<"speakers">> => [Speaker(100,2,1),Speaker(50,0,0)]}},
                               <<"b">> => #{<<"audio">> => #{<<"speakers">> => [Speaker(10,5,2)]}},
                               <<"c">> => #{}}},
    #{reporting := 3,expected := 3,totals := T,devices := [One|_]}=ba_cli_statistics:summarize(Graph),
    ?assertEqual(160,maps:get(packets,T)),
    ?assertEqual(7,maps:get(missing_frames,T)),
    ?assertEqual(3,maps:get(primary_changes,T)),
    ?assertEqual(0,maps:get(late,T)),
    ?assertMatch(#{name := <<"One">>,streams := 2},One).

config_rewrite_puts_runtime_keys_in_the_runtime_map_test() ->
    Path=filename:join(["/tmp","ba_config_set_"++integer_to_list(erlang:unique_integer([positive]))]),
    ok=file:write_file(Path,"{muted,true}.\n{runtime,#{keep => 1}}.\n"),
    ok=swarm_settings:rewrite(Path,<<"audio_packet_wait_experiment">>,true),
    ok=swarm_settings:rewrite(Path,<<"debug">>,true),
    {ok,Terms}=file:consult(Path),
    ?assertEqual({runtime,#{keep => 1,audio_packet_wait_experiment => true}},lists:keyfind(runtime,1,Terms)),
    ?assertEqual({debug,true},lists:keyfind(debug,1,Terms)),
    ?assertEqual({muted,true},lists:keyfind(muted,1,Terms)),
    ?assertEqual({error,debug_must_be_true_or_false},swarm_settings:rewrite(Path,<<"debug">>,1)),
    ?assertEqual({error,invalid_setting_name},swarm_settings:rewrite(Path,<<"Bad Name">>,true)),
    file:delete(Path).

unknown_setting_stays_binary_test() ->
    Name= <<"custom_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Path=filename:join("/tmp","ba_config_"++binary_to_list(Name)),
    try
        ok=swarm_settings:rewrite(Path,Name,42),
        ?assertMatch({ok,#{key := Name,value := 42}},swarm_settings:lookup_file(Path,Name)),
        ?assertError(badarg,binary_to_existing_atom(Name))
    after file:delete(Path) end.
