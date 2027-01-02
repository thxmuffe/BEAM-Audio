-module(ba_connection_map_tests).
-include_lib("eunit/include/eunit.hrl").

negative_monotonic_readings_advance_graph_time_test() ->
    First=ba_device_report:changed_at_us([-25,-30]),
    ?assertEqual((erlang:time_offset(millisecond)-25)*1000,First),
    ?assertEqual(First+5000,ba_device_report:changed_at_us([-20,-30])).

stream_source_key_survives_graph_collection_test() ->
    Peer=binary:copy(<<"B">>,64),Device=binary:copy(<<"A">>,64),Attempt=binary:copy(<<"C">>,32),
    Endpoint=(endpoint(<<"provider">>,Device,Attempt,false,1))#{<<"source_key">> => <<"microphone">>},
    Snap=(snapshot(Peer,[Device],[Endpoint]))#{<<"relayed">> => []},
    Report=ba_device_report:report(Snap),
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Report),Peer,<<"session">>),
    {ok,#{stream_graph := #{edges := [Edge]}}}=ba_connection_map:merge([Decoded]),
    ?assertMatch(#{provider_endpoint := #{<<"source_key">> := <<"microphone">>}},Edge),
    [?assertEqual(error,ba_device_report:decode(ba_device_report:encode(
        Snap#{<<"media">> := [Endpoint#{<<"source_key">> := Bad}]}),Peer,<<"session">>))
     || Bad <- [<<>>,123,binary:copy(<<"x">>,129)]].

native_diagnostic_fields_do_not_make_graph_reports_invalid_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),
    {ok,Graph}=swarm_local_graph:start_link(),
    true=register(ba_audio_engine,self()),
    try
        _=swarm_published_state:open(ba_audio_connection_stats),
        ok=swarm_published_state:publish(ba_audio_connection_stats,#{engine => self(),connections => [],
            audio => #{callbacks => 40,speakers => [#{ssrc => 7,packets => 90,rate => 48000,
                delay_ms => 200,incidents => #{}}],captures => [#{ssrc => 8,sent => 12,
                rate => 48000,frames => 1920,incidents => #{}}]},on_air => true}),
        #{<<"audio">> := Audio}=ba_device_report:changed_fields(ba_audio_handler_state),
        ?assertEqual(true,maps:get(<<"on_air">>,Audio)),
        ?assertEqual([],maps:get(<<"heard_on_air">>,Audio)),
        ?assertEqual([#{<<"ssrc">> => 7,<<"packets">> => 90}],maps:get(<<"speakers">>,Audio)),
        ?assertEqual([#{<<"ssrc">> => 8,<<"sent">> => 12}],maps:get(<<"captures">>,Audio)),
        Peer=binary:copy(<<"B">>,64),
        Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"audio">> => Audio},
        ?assertMatch({ok,_},ba_device_report:decode(ba_device_report:encode(Remote),Peer,<<"session">>))
    after unregister(ba_audio_engine),gen_server:stop(Graph),gen_server:stop(PubSub) end.

graph_carries_validated_gossip_transport_counts_test() ->
    Peer=binary:copy(<<"B">>,64),
    Counts=#{<<"sent">> => 10,<<"received">> => 12,<<"sent_bytes">> => 1000,
             <<"received_bytes">> => 1200,<<"send_errors">> => 0,<<"started_at_ms">> => 1},
    Snap=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"gossip_transport">> => Counts},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Snap),Peer,<<"session">>),
    {ok,#{devices := #{Peer := #{<<"gossip_transport">> := Counts}},
          stats := #{gossip_reporting_devices := 1,gossip_sent := 10,gossip_received := 12}}}=
        ba_connection_map:merge([Decoded]),
    Invalid=Snap#{<<"gossip_transport">> := Counts#{<<"sent">> := -1}},
    ?assertEqual(error,ba_device_report:decode(ba_device_report:encode(Invalid),Peer,<<"session">>)).

graph_sums_gossip_kinds_across_devices_test() ->
    One=binary:copy(<<"B">>,64),Two=binary:copy(<<"C">>,64),
    Report=fun(Peer,Kinds) ->
        {ok,D}=ba_device_report:decode(ba_device_report:encode(
            (snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"gossip_kinds">> => Kinds}),Peer,<<"session">>),D end,
    A=#{<<"playback">> => #{<<"published">> => [2,200],<<"duplicate">> => [5,500]},<<"repair">> => #{<<"want">> => [1,60]}},
    B=#{<<"playback">> => #{<<"published">> => [3,300],<<"received">> => [7,700]}},
    {ok,#{stats := #{gossip_kinds := Sum}}}=ba_connection_map:merge([Report(One,A),Report(Two,B)]),
    ?assertEqual(#{<<"playback">> => #{<<"published">> => [5,500],<<"duplicate">> => [5,500],<<"received">> => [7,700]},
                  <<"repair">> => #{<<"want">> => [1,60]}},Sum),
    Bad=(snapshot(One,[],[]))#{<<"relayed">> => [],<<"gossip_kinds">> => #{<<"playback">> => #{<<"published">> => [-1,0]}}},
    ?assertEqual(error,ba_device_report:decode(ba_device_report:encode(Bad),One,<<"session">>)).

graph_counts_how_many_devices_rate_each_way_test() ->
    One=binary:copy(<<"B">>,64),Two=binary:copy(<<"C">>,64),Three=binary:copy(<<"D">>,64),
    Report=fun(Peer,Rating) ->
        {ok,D}=ba_device_report:decode(ba_device_report:encode(
            (snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"rating">> => Rating}),Peer,<<"session">>),D end,
    {ok,#{stats := #{ratings := Sum}}}=ba_connection_map:merge([
        Report(One,#{<<"delay">> => 2,<<"availability">> => 0}),
        Report(Two,#{<<"delay">> => 0,<<"availability">> => 0}),
        Report(Three,#{<<"availability">> => 1})]),
    ?assertEqual(#{<<"delay">> => #{<<"slow">> => 1,<<"quick">> => 1},
                   <<"availability">> => #{<<"idle">> => 2,<<"working">> => 1}},Sum),
    Bad=(snapshot(One,[],[]))#{<<"relayed">> => [],<<"rating">> => #{<<"delay">> => 9,<<"availability">> => 0}},
    ?assertEqual(error,ba_device_report:decode(ba_device_report:encode(Bad),One,<<"session">>)).

compressed_graph_report_roundtrip_and_limit_test() ->
    Device=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Attempt=binary:copy(<<"C">>,32),
    Remote=(snapshot(Peer,[Device],[endpoint(<<"provider">>,Device,Attempt,false,1)]))#{<<"relayed">> => []},
    Encoded=ba_device_report:encode(Remote),
    ?assertMatch(<<0,_/binary>>,Encoded),
    ?assertEqual({ok,Remote},ba_device_report:decode(Encoded,Peer,<<"session">>)),
    Legacy=swarm_cose:encode(maps:without([<<"device">>,<<"session">>],Remote)),
    ?assertEqual({ok,Remote},ba_device_report:decode(Legacy,Peer,<<"session">>)),
    Bomb=zlib:compress(binary:copy(<<0>>,131073)),
    ?assertEqual(error,ba_device_report:decode(<<0,Bomb/binary>>,Peer,<<"session">>)),
    ?assertEqual(error,ba_device_report:decode(<<0,1,2>>,Peer,<<"session">>)).

graph_nodes_carry_audio_measurements_test() ->
    Peer=binary:copy(<<"B">>,64),
    History=[#{<<"at_ms">> => 2,<<"value">> => 640},#{<<"at_ms">> => 1,<<"value">> => 910}],
    Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"audio_measurements">> => #{<<"speaker_start_ms">> => History}},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Remote),Peer,<<"session">>),
    {ok,#{devices := #{Peer := #{<<"audio_measurements">> := #{<<"speaker_start_ms">> := History}}}}}=
        ba_connection_map:merge([Decoded]),
    Audio=#{<<"callbacks">> => 40,<<"speakers">> => [#{<<"ssrc">> => 7,<<"packets">> => 90,<<"late">> => 0,
        <<"missing_frames">> => 0,<<"jumps">> => 0,<<"longest_run_ms">> => 1500,<<"retry_requests">> => 0,
        <<"recovered">> => 0,<<"standby_recovered">> => 0}],<<"captures">> => [],
        <<"levels">> => #{<<"speaker">> => #{<<"peak_db">> => -12.5,<<"rms_db">> => -20.0,<<"meter_age_ms">> => 40}}},
    WithAudio=Remote#{<<"audio">> => Audio},
    {ok,DecodedAudio}=ba_device_report:decode(ba_device_report:encode(WithAudio),Peer,<<"session">>),
    {ok,#{devices := #{Peer := #{<<"audio">> := Audio}}}}=ba_connection_map:merge([DecodedAudio]),
    Unknown=WithAudio#{<<"audio">> := Audio#{<<"speakers">> := [#{<<"secret">> => 1}]}},
    ?assertMatch({ok,#{<<"audio">> := #{<<"speakers">> := [None]}}} when None=:=#{},
        ba_device_report:decode(ba_device_report:encode(Unknown),Peer,<<"session">>)),
    TooLong=Remote#{<<"audio_measurements">> := #{<<"speaker_start_ms">> => lists:duplicate(17,hd(History))}},
    ?assertEqual(error,ba_device_report:decode(ba_device_report:encode(TooLong),Peer,<<"session">>)).

%% A newer Device measures more: what this build does not know is left out, the rest stays.
newer_reports_keep_their_known_part_test() ->
    Peer=binary:copy(<<"B">>,64),
    Decode=fun(R) -> ba_device_report:decode(ba_device_report:encode(R),Peer,<<"session">>) end,
    Meter=#{<<"peak_db">> => -12.5},
    Audio=#{<<"callbacks">> => 4,<<"speakers">> => [#{<<"ssrc">> => 7}],<<"captures">> => [],<<"levels">> => #{<<"speaker">> => Meter}},
    Clock=#{<<"synchronized">> => true,<<"ntp_readings">> => 3},
    Build=#{<<"version">> => <<"1">>,<<"started_s">> => 1},
    Known=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"audio">> => Audio,<<"clock">> => Clock,<<"build">> => Build},
    New=#{<<"new">> => <<"value">>},
    Newer=(maps:merge(Known,New))#{<<"clock">> := maps:merge(Clock,New),<<"build">> := maps:merge(Build,New),
        <<"audio">> := (maps:merge(Audio,New))#{<<"speakers">> := [New#{<<"ssrc">> => 7}],
            <<"levels">> := #{<<"speaker">> => maps:merge(Meter,New)}}},
    {ok,Expected}=Decode(Known),
    ?assertEqual({ok,Expected},Decode(Newer)).

%% A known field that is wrong refuses the report; it is never taken for a new one.
wrong_known_fields_refuse_the_report_test() ->
    Peer=binary:copy(<<"B">>,64),
    Report=(snapshot(Peer,[],[]))#{<<"relayed">> => []},
    [?assertEqual({Field,error},{Field,ba_device_report:decode(ba_device_report:encode(Report#{Field => <<"wrong">>}),Peer,<<"session">>)})
     || Field <- [<<"at_us">>,<<"direct">>,<<"neighbours">>,<<"relayed">>,<<"media">>,<<"errors">>,<<"audio">>,
        <<"audio_measurements">>,<<"clock">>,<<"gossip_transport">>,<<"gossip_kinds">>,<<"gossip_scheduling">>,
        <<"gossip_synchronization">>,<<"rating">>,<<"addresses">>,<<"build">>,<<"needs_ms">>]].

a_graph_node_carries_the_response_time_its_device_needs_test() ->
    Peer=binary:copy(<<"B">>,64),
    Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"needs_ms">> => 2100},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Remote),Peer,<<"session">>),
    ?assertMatch({ok,#{devices := #{Peer := #{<<"needs_ms">> := 2100}}}},ba_connection_map:merge([Decoded])).

%% LAN addresses travel with the node for the graph header; only IPv4 text passes.
graph_nodes_carry_lan_addresses_test() ->
    Peer=binary:copy(<<"B">>,64),
    Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => [],<<"addresses">> => [<<"192.168.1.20">>]},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(Remote),Peer,<<"session">>),
    {ok,#{devices := #{Peer := #{<<"addresses">> := [<<"192.168.1.20">>]}}}}=ba_connection_map:merge([Decoded]),
    [?assertEqual(error,ba_device_report:decode(ba_device_report:encode(Remote#{<<"addresses">> := Bad}),Peer,<<"session">>))
     || Bad <- [[<<"fe80::1">>],[<<"<b>">>],lists:duplicate(5,<<"10.0.0.1">>),<<"10.0.0.1">>]].

%% The build and start time travel with the node; an older Device sends none.
graph_nodes_carry_the_build_test() ->
    Peer=binary:copy(<<"B">>,64),
    Build=#{<<"version">> => <<"dc070bd+ 2026-12-22 19:15">>,<<"started_s">> => 1798000000},
    Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => []},
    Decode=fun(R) -> ba_device_report:decode(ba_device_report:encode(R),Peer,<<"session">>) end,
    {ok,Decoded}=Decode(Remote#{<<"build">> => Build}),
    {ok,#{devices := #{Peer := #{<<"build">> := Build}}}}=ba_connection_map:merge([Decoded]),
    ?assertMatch({ok,_},Decode(Remote)),
    [?assertEqual(error,Decode(Remote#{<<"build">> => Bad}))
     || Bad <- [Build#{<<"version">> := <<"a\e[31m">>},Build#{<<"started_s">> := -1},<<"1">>]].

%% The clock travels with the node; a report without it (an older Device) still decodes.
graph_nodes_carry_the_clock_test() ->
    Peer=binary:copy(<<"B">>,64),
    Remote=(snapshot(Peer,[],[]))#{<<"relayed">> => []},
    Clock=#{<<"synchronized">> => true,<<"ntp_readings">> => 3,<<"error">> => <<"timeout">>},
    WithClock=Remote#{<<"clock">> => Clock},
    {ok,Decoded}=ba_device_report:decode(ba_device_report:encode(WithClock),Peer,<<"session">>),
    {ok,#{devices := #{Peer := #{<<"clock">> := Clock}}}}=ba_connection_map:merge([Decoded]),
    ?assertMatch({ok,_},ba_device_report:decode(ba_device_report:encode(Remote),Peer,<<"session">>)),
    [?assertEqual(error,ba_device_report:decode(ba_device_report:encode(Remote#{<<"clock">> => Bad}),Peer,<<"session">>))
        || Bad <- [Clock#{<<"ntp_readings">> := -1},Clock#{<<"error">> := binary:copy(<<"x">>,65)},
                   maps:remove(<<"synchronized">>,Clock)]].

reports_one_sided_edges_in_a_local_graph_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"attempt">>,true,7)]),
    {ok,Graph}=ba_connection_map:merge([A]),
    ?assertMatch(#{neighbour_graph := #{nodes := [<<"a">>,<<"b">>],
        edges := [#{a := <<"a">>,b := <<"b">>,reported_by := [<<"a">>]}]},
        stream_graph := #{nodes := [<<"a">>,<<"b">>],
        edges := [#{open := false,held := true,audio_sent := 7,receiver_endpoint := null}]}},Graph).

lists_configured_neighbours_with_missing_links_test() ->
    A=(snapshot(<<"a">>,[<<"b">>],[]))#{<<"neighbours">> := [<<"b">>,<<"c">>]},
    {ok,Graph}=ba_connection_map:merge([A]),
    ?assertMatch(#{neighbour_graph := #{nodes := [<<"a">>,<<"b">>,<<"c">>],
        edges := [#{route := direct},#{b := <<"c">>,route := missing}]},
        stats := #{neighbour_connections := 1}},Graph).

session_graph_includes_devices_that_report_presence_without_connections_test() ->
    {ok,Graph}=ba_connection_map:merge([snapshot(<<"a">>,[<<"b">>],[])]),
    Names=#{<<"a">> => <<"Mac">>,<<"c">> => <<"Phone">>},
    ?assertMatch(#{coverage := #{reported := 1,missing := [<<"b">>,<<"c">>]},
        names := Names,neighbour_graph := #{nodes := [<<"a">>,<<"b">>,<<"c">>],edges := [_]},
        stream_graph := #{nodes := [<<"a">>,<<"c">>],edges := []}},
        ba_connection_map:with_presence(Graph,Names,[<<"b">>])).

graph_reports_supply_names_without_discovery_test() ->
    A=(snapshot(<<"a">>,[<<"b">>],[]))#{<<"device_name">> => <<"Mac">>},
    {ok,Graph}=ba_connection_map:merge([A,snapshot(<<"c">>,[],[])]),
    ?assertMatch(#{names := #{<<"a">> := <<"Mac">>,<<"c">> := <<"c">>},
                   coverage := #{reported := 2,missing := [<<"b">>]}},
                 ba_connection_map:with_presence(Graph,#{},[])),
    ?assertMatch({reply,{ok,[#{snapshot := A}]},#{}},
                 swarm_collection:handle_call({collect,monitor_graph,A,100,200,1,make_ref()},self(),#{})).

previous_collection_cannot_supply_a_new_graph_test() ->
    Device=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Request= <<"new-request">>,
    C=#{kind => monitor_graph,deadline => erlang:monotonic_time(millisecond)+2000,
        expires => 1000,rows => #{Device => #{snapshot => snapshot(Device,[],[])}},blocks => #{}},
    Current=#{Request => C},
    OldBlock={graph_block,Peer,<<"previous-request">>,0,
        #{<<"data">> => <<"old report">>,<<"more">> => false,<<"expires_ms">> => 1000}},
    ?assertEqual({noreply,Current},swarm_collection:handle_cast(OldBlock,Current)).

monitor_collection_reassembles_out_of_order_graph_blocks_test() ->
    Device=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Request= <<"request">>,
    Self=snapshot(Device,[],[]),
    Attempt=binary:copy(<<"A">>,32),
    Remote=(snapshot(Peer,[Device],[endpoint(<<"provider">>,Device,Attempt,false,1)]))#{<<"relayed">> => []},
    <<First:100/binary,Last/binary>>=swarm_cose:encode(maps:without([<<"device">>,<<"session">>],Remote)),
    Timer=erlang:start_timer(2000,self(),idle),
    Collection=#{kind => monitor_graph,deadline => erlang:monotonic_time(millisecond)+2000,
                 expires => 1000,rows => #{Device => #{snapshot => Self}},blocks => #{},
                 idle => 2000,timer => Timer,limit => infinity},
    Block=fun(N,Data,More) -> {graph_block,Peer,Request,N,#{<<"data">> => Data,<<"more">> => More,<<"expires_ms">> => 1000}} end,
    {noreply,#{Request := Partial}=Next}=swarm_collection:handle_cast(Block(1,Last,false),#{Request => Collection}),
    ?assertEqual([Device],maps:keys(maps:get(rows,Partial))),
    {noreply,#{Request := Result}}=swarm_collection:handle_cast(Block(0,First,true),Next),
    erlang:cancel_timer(maps:get(timer,Result)),
    ?assertMatch(#{Peer := #{snapshot := Remote}},maps:get(rows,Result)).

fixed_duration_collection_waits_even_when_graph_is_complete_test() ->
    Device=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Request= <<"timed">>,Tag=make_ref(),
    Self=#{id => Device,snapshot => snapshot(Device,[Peer],[])},
    Remote=(snapshot(Peer,[Device],[]))#{<<"relayed">> => []},
    Data=swarm_cose:encode(maps:without([<<"device">>,<<"session">>],Remote)),
    Max=erlang:start_timer(5000,self(),deadline),
    Collection=#{kind => monitor_graph,deadline => erlang:monotonic_time(millisecond)+5000,
        expires => 1000,rows => #{Device => Self},blocks => #{},idle => 5000,
        timer => erlang:start_timer(5000,self(),idle),max => Max,limit => infinity,from => {self(),Tag}},
    Block={graph_block,Peer,Request,0,#{<<"data">> => Data,<<"more">> => false,<<"expires_ms">> => 1000}},
    {noreply,#{Request := Updated}=Pending}=swarm_collection:handle_cast(Block,#{Request => Collection}),
    ?assertEqual(2,map_size(maps:get(rows,Updated))),
    receive {Tag,_} -> error(finished_early) after 0 -> ok end,
    ?assertEqual({noreply,#{}},swarm_collection:handle_info({timeout,Max,{deadline,Request}},Pending)),
    receive {Tag,{ok,Rows}} -> ?assertEqual(2,length(Rows)) after 0 -> error(no_timed_result) end,
    %% Expiry also returns a partial graph instead of requiring its missing peer.
    Partial=Collection#{timer := erlang:start_timer(5000,self(),idle)},
    ?assertEqual({noreply,#{}},swarm_collection:handle_info({timeout,Max,{deadline,Request}},#{Request => Partial})),
    receive {Tag,{ok,[Self]}} -> ok after 0 -> error(no_partial_result) end.

monitor_collection_finishes_at_explicit_report_limit_test() ->
    Device=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),Request= <<"request">>,
    Attempt=binary:copy(<<"A">>,32),
    Remote=(snapshot(Peer,[Device],[endpoint(<<"provider">>,Device,Attempt,false,1)]))#{<<"relayed">> => []},
    Data=swarm_cose:encode(maps:without([<<"device">>,<<"session">>],Remote)),
    Tag=make_ref(),
    Collection=#{kind => monitor_graph,deadline => erlang:monotonic_time(millisecond)+60000,
                 expires => 1000,rows => #{Device => #{id => Device,snapshot => snapshot(Device,[Peer],[])}},blocks => #{},
                 idle => 60000,timer => erlang:start_timer(60000,self(),idle),
                 max => erlang:start_timer(60000,self(),deadline),limit => 2,from => {self(),Tag}},
    Block={graph_block,Peer,Request,0,#{<<"data">> => Data,<<"more">> => false,<<"expires_ms">> => 1000}},
    ?assertEqual({noreply,#{}},swarm_collection:handle_cast(Block,#{Request => Collection})),
    receive {Tag,{ok,Rows}} -> ?assertEqual([Device,Peer],lists:sort([Id || #{id := Id} <- Rows]))
    after 0 -> error(not_finished) end.

joins_media_endpoints_by_direction_and_attempt_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"match">>,false,9)]),
    B=snapshot(<<"b">>,[<<"a">>],[endpoint(<<"receiver">>,<<"a">>,<<"match">>,false,0),
                                  endpoint(<<"receiver">>,<<"a">>,<<"other">>,false,0)]),
    {ok,Graph}=ba_connection_map:merge([B,A]),
    ?assertMatch(#{neighbour_graph := #{edges := [#{reported_by := [<<"a">>,<<"b">>]}]},
        stream_graph := #{edges := [
            #{provider := <<"a">>,listener := <<"b">>,attempt := <<"match">>,open := true,audio_sent := 9},
            #{provider := <<"a">>,listener := <<"b">>,attempt := <<"other">>,open := false,held := null}
        ]}},Graph).

rejects_snapshots_from_different_sessions_test() ->
    A=snapshot(<<"a">>,[],[]),
    B=(snapshot(<<"b">>,[],[]))#{<<"session">> := <<"other">>},
    ?assertEqual({error,mixed_sessions},ba_connection_map:merge([A,B])).

graph_statistics_count_paths_in_nodes_test() ->
    A=snapshot(<<"a">>,[<<"b">>],[endpoint(<<"provider">>,<<"b">>,<<"ab">>,false,9)]),
    B=snapshot(<<"b">>,[<<"a">>,<<"c">>],[endpoint(<<"receiver">>,<<"a">>,<<"ab">>,false,0),
        endpoint(<<"provider">>,<<"c">>,<<"bc">>,false,9)]),
    C=snapshot(<<"c">>,[<<"b">>,<<"d">>],[endpoint(<<"receiver">>,<<"b">>,<<"bc">>,false,0),
        endpoint(<<"provider">>,<<"d">>,<<"cd">>,true,0)]),
    D=snapshot(<<"d">>,[<<"c">>],[endpoint(<<"receiver">>,<<"c">>,<<"cd">>,false,0)]),
    {ok,#{stats := Stats}}=ba_connection_map:merge([A,B,C,D]),
    ?assertMatch(#{neighbour_connections := 3,stream_connections := 3,open_streams := 3,held_streams := 1,
        neighbour_path_nodes := #{min := 2,max := 4},active_stream_path_nodes := #{min := 2,max := 3}},Stats).

sixteen_device_graphs_include_every_local_neighbour_and_relay_test() ->
    Devices=[list_to_binary(io_lib:format("~2..0B",[N])) || N <- lists:seq(1,16)],
    [Publisher|_]=Devices,
    Pairs=lists:zip(lists:droplast(Devices),tl(Devices)),
    Quiet=[snapshot(D,[B || {A,B} <- Pairs++[{Y,X} || {X,Y} <- Pairs],A=:=D],[]) || D <- Devices],
    [begin
        {ok,#{neighbour_graph := #{nodes := Nodes}}}=ba_connection_map:merge([S]),
        ?assertEqual(lists:sort([D|Neighbours]),Nodes)
     end || #{<<"device">> := D,<<"neighbours">> := Neighbours}=S <- Quiet],
    {ok,#{neighbour_graph := #{nodes := Devices},stream_graph := #{nodes := Devices,edges := []},
          stats := #{neighbour_path_nodes := #{min := 2,max := 16}}}}=ba_connection_map:merge(Quiet),
    OnAir=[S#{<<"media">> := [endpoint(<<"provider">>,B,A,false,9) || {A,B} <- Pairs,A=:=D]++
                            [endpoint(<<"receiver">>,A,A,false,0) || {A,B} <- Pairs,B=:=D]}
           || #{<<"device">> := D}=S <- Quiet],
    {ok,#{stream_graph := #{nodes := Devices,edges := [#{provider := Publisher}|_]},
          stats := #{open_streams := 15,active_stream_path_nodes := #{min := 2,max := 16}}}}=
        ba_connection_map:merge(OnAir).

server_routed_gossip_is_visible_and_excluded_from_direct_paths_test() ->
    A=(snapshot(<<"a">>,[<<"b">>],[]))#{<<"relayed">> => [<<"b">>,<<"c">>]},
    {ok,Graph}=ba_connection_map:merge([A]),
    ?assertMatch(#{neighbour_graph := #{nodes := [<<"a">>,<<"b">>,<<"c">>],
        edges := [#{b := <<"b">>,route := direct},#{b := <<"c">>,route := server}]},
        stats := #{neighbour_connections := 2,neighbour_path_nodes := #{min := 2,max := 2}}},Graph),
    Legacy=maps:remove(stats,Graph),
    ?assertEqual(maps:get(stats,Graph),ba_connection_map:statistics(
        json:decode(iolist_to_binary(json:encode(Legacy))))).

snapshot(Device,Direct,Media) ->
    #{<<"device">> => Device,<<"session">> => <<"session">>,<<"direct">> => Direct,
      <<"neighbours">> => Direct,<<"media">> => Media,<<"at_us">> => 1,<<"errors">> => []}.

endpoint(Role,Peer,Attempt,Held,Sent) ->
    #{<<"role">> => Role,<<"peer">> => Peer,<<"attempt">> => Attempt,<<"ssrc">> => 1,
      <<"open">> => true,<<"connected">> => true,<<"held">> => Held,
      <<"native">> => [#{<<"audio_sent">> => Sent,<<"audio_send_errors">> => 0}]}.

late_speaker_is_flagged_in_the_reported_levels_test() ->
    Level=#{<<"peak_db">> => -96.0,<<"rms_db">> => -96.0,<<"meter_age_ms">> => 200},
    Device=fun(Late,Packets,Share) -> #{<<"audio">> => #{<<"levels">> => #{<<"speaker">> => Level},
        <<"speakers">> => [#{<<"late">> => Late,<<"packets">> => Packets,<<"late_share">> => Share}]}} end,
    Levels=ba_connection_map:reported_levels(#{devices => #{<<"phone">> => Device(49408,8000,100),<<"mac">> => Device(0,8000,0),
                                                           <<"recovered">> => Device(49408,100,0)}}),
    ?assertMatch(#{<<"speaker">> := #{<<"late">> := true,<<"peak_db">> := -96.0}},maps:get(<<"phone">>,Levels)),
    ?assertEqual(false,maps:is_key(<<"late">>,maps:get(<<"speaker">>,maps:get(<<"mac">>,Levels)))),
    ?assertEqual(false,maps:is_key(<<"late">>,maps:get(<<"speaker">>,maps:get(<<"recovered">>,Levels)))).
