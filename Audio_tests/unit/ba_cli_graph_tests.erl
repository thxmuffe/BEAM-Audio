-module(ba_cli_graph_tests).
-include_lib("eunit/include/eunit.hrl").

-define(CLOCK,#{<<"synchronized">> => true,<<"ntp_readings">> => 1}).
-define(SPEAKER,#{<<"packets">> => 90,<<"retry_requests">> => 0,<<"longest_run_ms">> => 1500}).

%% Links as {A,B,Route}; every Device reported with four neighbours and a clock.
graph(Links) ->
    Nodes=lists:usort([D || {A,B,_} <- Links,D <- [A,B]]),
    #{<<"names">> => maps:from_list([{D,string:uppercase(D)} || D <- Nodes]),
      <<"devices">> => maps:from_list([{D,#{<<"neighbours">> => [<<"w">>,<<"x">>,<<"y">>,<<"z">>],<<"clock">> => ?CLOCK}} || D <- Nodes]),
      <<"coverage">> => #{<<"missing">> => []},
      <<"neighbour_graph">> => #{<<"edges">> => [#{<<"a">> => A,<<"b">> => B,<<"route">> => R} || {A,B,R} <- Links]},
      <<"stream_graph">> => #{<<"edges">> => []}}.

failed(Checks) -> maps:from_list([{N,D} || #{name := N,passed := false,details := D} <- Checks]).
device(G,D,Fun) -> G#{<<"devices">> := maps:update_with(D,Fun,maps:get(<<"devices">>,G))}.

joined_needs_presence_reports_and_a_neighbour_test() ->
    G=graph([{<<"a">>,<<"b">>,<<"direct">>},{<<"b">>,<<"c">>,<<"server">>}]),
    ?assertEqual(#{},failed(ba_cli_graph:checks(joined,G,#{}))),
    ?assertMatch(#{<<"Devices in the Session">> := [<<"3/4 present">>]},failed(ba_cli_graph:checks(joined,G,#{expect => 4}))),
    Lonely=device(G,<<"c">>,fun(R) -> R#{<<"neighbours">> := []} end),
    ?assertEqual(#{<<"Devices with neighbours">> => [<<"no neighbours: C">>]},failed(ba_cli_graph:checks(joined,Lonely,#{}))),
    Missing=G#{<<"coverage">> := #{<<"missing">> => [<<"c">>]}},
    ?assertMatch(#{<<"Devices reported to the Monitor">> := [_,<<"no report from C">>]},failed(ba_cli_graph:checks(joined,Missing,#{}))).

settled_uses_monitor_target_test() ->
    G=graph([{<<"a">>,D,<<"direct">>} || D <- [<<"b">>,<<"c">>,<<"d">>,<<"e">>,<<"f">>,<<"g">>,<<"h">>]]),
    ?assertMatch(#{<<"Neighbour search converged (7 each)">> := _},failed(ba_cli_graph:checks(settled,G,#{}))),
    ?assertEqual(#{},failed(ba_cli_graph:checks(settled,G,#{target => 4}))).

settled_needs_the_neighbour_target_direct_links_and_clocks_test() ->
    Ring=[{<<"a">>,<<"b">>,<<"direct">>},{<<"b">>,<<"c">>,<<"direct">>},{<<"c">>,<<"d">>,<<"direct">>},{<<"d">>,<<"e">>,<<"server">>}],
    Problems=failed(ba_cli_graph:checks(playing,device(graph(Ring),<<"c">>,fun(R) ->
        R#{<<"neighbours">> := [<<"b">>,<<"d">>],<<"clock">> := maps:put(<<"error">>,<<"timeout">>,?CLOCK)} end),#{})),
    ?assertEqual([<<"below 4 neighbours: C: 2">>],maps:get(<<"Neighbour search converged (4 each)">>,Problems)),
    ?assertEqual([<<"4/5 in one direct-link group">>,<<"not reached: E">>],maps:get(<<"Devices reachable over UDP">>,Problems)),
    ?assertEqual([<<"C: last time-server read failed: timeout">>],maps:get(<<"Clocks synchronized">>,Problems)),
    %% Three Devices can give each other only two neighbours.
    Small=graph([{<<"a">>,<<"b">>,<<"direct">>},{<<"b">>,<<"c">>,<<"direct">>}]),
    Two=maps:map(fun(_,R) -> R#{<<"neighbours">> := [<<"p">>,<<"q">>]} end,maps:get(<<"devices">>,Small)),
    ?assertNot(maps:is_key(<<"Neighbour search converged (2 each)">>,failed(ba_cli_graph:checks(playing,Small#{<<"devices">> := Two},#{})))).

playing_needs_open_paths_and_each_listener_playing_test() ->
    Links=[{<<"m">>,<<"a">>,<<"direct">>},{<<"a">>,<<"b">>,<<"direct">>},{<<"b">>,<<"c">>,<<"direct">>}],
    G0=maps:fold(fun(D,_,G) -> device(G,D,fun(R) -> R#{<<"audio">> => #{<<"speakers">> => [?SPEAKER],
            <<"heard_on_air">> => [<<"a">>],
            <<"levels">> => #{<<"speaker">> => #{<<"peak_db">> => -12.0}}},
            <<"audio_measurements">> => #{<<"speaker_start_ms">> => [#{<<"value">> => 600}]}} end) end,
        graph(Links),#{<<"b">> => 1,<<"c">> => 1}),
    G1=device(device(G0,<<"a">>,fun(R) -> R#{<<"audio">> => #{<<"on_air">> => true,<<"heard_on_air">> => []}} end),
              <<"m">>,fun(R) -> R#{<<"audio">> => #{}} end),
    Stream=fun(P,L,Open,Held) -> #{<<"provider">> => P,<<"listener">> => L,<<"open">> => Open,<<"held">> => Held} end,
    Playing=G1#{<<"stream_graph">> := #{<<"edges">> => [Stream(<<"a">>,<<"b">>,true,false),Stream(<<"b">>,<<"c">>,true,false)]}},
    ?assertEqual(#{},failed(ba_cli_graph:checks(playing,Playing,#{monitor => <<"m">>}))),
    NoMeter=device(Playing,<<"c">>,fun(R) -> R#{<<"audio">> := maps:remove(<<"levels">>,maps:get(<<"audio">>,R))} end),
    ?assertMatch(#{<<"Listeners playing">> := [<<"C: no fresh speaker meter">>]},
        failed(ba_cli_graph:checks(playing,NoMeter,#{monitor => <<"m">>}))),
    ?assertMatch(#{<<"coverage">> := #{<<"complete">> := true,<<"active_without_speaker_meter">> := [<<"c">>]}},
        ba_cli_graph:coverage(NoMeter,4)),
    Held=G1#{<<"stream_graph">> := #{<<"edges">> => [Stream(<<"a">>,<<"b">>,true,false),Stream(<<"b">>,<<"c">>,true,true)]}},
    ?assertEqual(#{<<"Open audio path to every listener">> => [<<"1 on air; 1/2 listeners reached">>,<<"not reached: C">>]},
                 failed(ba_cli_graph:checks(playing,Held,#{monitor => <<"m">>}))),
    Quiet=device(Playing,<<"c">>,fun(R) -> R#{<<"audio">> := #{<<"speakers">> => [maps:put(<<"longest_run_ms">>,200,?SPEAKER)],
        <<"heard_on_air">> => [<<"a">>],<<"levels">> => #{<<"speaker">> => #{<<"peak_db">> => -12.0}}}} end),
    ?assertEqual(#{<<"Listeners playing">> => [<<"C: no 1000 ms of consecutive audio">>]},
                 failed(ba_cli_graph:checks(playing,Quiet,#{monitor => <<"m">>}))),
    Lossy=fun(Field,Value) -> device(Playing,<<"c">>,fun(R) -> R#{<<"audio">> := #{<<"speakers">> => [maps:put(Field,Value,?SPEAKER)],
        <<"heard_on_air">> => [<<"a">>],<<"levels">> => #{<<"speaker">> => #{<<"peak_db">> => -12.0}}}} end) end,
    Context=#{monitor => <<"m">>},
    ?assertEqual(#{},failed(ba_cli_graph:checks(playing,Lossy(<<"late">>,0),Context))),
    ?assertEqual(#{<<"Listeners playing">> => [<<"C: late packets above 1% of received packets (5 late of 90)">>]},
                 failed(ba_cli_graph:checks(playing,Lossy(<<"late">>,5),Context))),
    ?assertEqual(#{<<"Listeners playing">> => [<<"C: missing frames above 1% of received packets (2 missing of 90)">>]},
                 failed(ba_cli_graph:checks(playing,Lossy(<<"missing_frames">>,2),Context))),
    %% A Device that still lists a Device that stopped sending, or never heard it, disagrees.
    Stale=device(Playing,<<"a">>,fun(R) -> R#{<<"audio">> := #{<<"on_air">> => false,<<"heard_on_air">> => []}} end),
    ?assertMatch(#{<<"Every Device agrees who is on air">> :=
        [<<"0 on air">>,<<"B: still lists 1 Device(s) that are not on air">>,<<"C: still lists 1 Device(s) that are not on air">>]},
        failed(ba_cli_graph:checks(silent,Stale,Context))),
    Deaf=device(Playing,<<"c">>,fun(R) -> R#{<<"audio">> := maps:put(<<"heard_on_air">>,[],maps:get(<<"audio">>,R))} end),
    ?assertEqual(#{<<"Every Device agrees who is on air">> => [<<"1 on air">>,<<"C: does not list 1 on air">>]},
        failed(ba_cli_graph:checks(playing,Deaf,Context))),
    Silent=device(Playing,<<"c">>,fun(R) -> R#{<<"audio">> := maps:remove(<<"heard_on_air">>,maps:get(<<"audio">>,R))} end),
    ?assertEqual(#{},failed(ba_cli_graph:checks(playing,Silent,Context))),
    ?assertMatch(#{<<"No audio streams">> := [<<"2 stream links">>]},failed(ba_cli_graph:checks(silent,Playing,#{}))),
    ?assertEqual(#{},failed(ba_cli_graph:checks(silent,G1,Context))).

parser_test() ->
    Spec=ba_cli:spec("/tmp"),
    ?assertMatch({ok,#{output := "graph",until := playing,wait := "60s",expect := 101},_,_},
        argparse:parse(["monitor","--output","graph","--until","playing","--wait","60s","--expect","101"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{createsession := true,reception := "ws://x"},_,_},
        argparse:parse(["monitor","--createsession","--reception","ws://x"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({ok,#{onair := false,devicename := "device-16"},["beamaudio","control"],_},
        argparse:parse(["control","--devicename","device-16","--onair","false"],Spec,#{progname => "beamaudio"})),
    ?assertMatch({error,_},argparse:parse(["monitor","--output","graph","--until","loud"],Spec,#{progname => "beamaudio"})).

coverage_expect_test() ->
    G=graph([{<<"a">>,<<"b">>,<<"direct">>}]),
    Check=fun(X,N) -> maps:get(<<"coverage">>,ba_cli_graph:coverage(X,N)) end,
    ?assertMatch(#{<<"complete">> := true},Check(G,2)),
    ?assertMatch(#{<<"complete">> := false,<<"missing_count">> := 202},Check(G,204)),
    ?assertMatch(#{<<"complete">> := false},Check(G,1)),
    ?assertMatch(#{<<"complete">> := false},Check(G#{<<"coverage">> := #{<<"missing">> => [<<"c">>]}},2)).

network_coverage_is_independent_of_speakers_test() ->
    G=maps:remove(<<"stream_graph">>,graph([{<<"a">>,<<"b">>,<<"direct">>}])),
    #{<<"coverage">> := Network}=swarm_cli_graph:coverage(G,2),
    #{<<"coverage">> := Combined}=ba_cli_graph:coverage(G,2),
    ?assertMatch(#{<<"complete">> := true},Network),
    ?assertEqual(Network,maps:without([<<"without_speaker_counters">>,<<"active_without_speaker_meter">>],Combined)),
    ?assertEqual([<<"a">>,<<"b">>],maps:get(<<"without_speaker_counters">>,Combined)).
