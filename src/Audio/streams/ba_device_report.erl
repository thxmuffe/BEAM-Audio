%% What this Device reports about itself for the Session graph: its own links,
%% streams, meters and counters, built when asked from the sections its parts
%% publish (never by calling them), and how the report travels. It holds public
%% Device IDs and bounded metadata, no worker state or credentials.
%% ba_connection_map puts the reports of several Devices together.
-module(ba_device_report).
-export([snapshot/0,own_levels/0,report/0,encode/1,decode/3]).
-ifdef(TEST).
-export([report/1,changed_at_us/1,changed_fields/1]).
-endif.

%% The published sections a report is made of (changed_fields/1).
-define(SECTIONS,[swarm_membership_state,swarm_direct_path_state,swarm_gossip_graph_state,ba_rating_state,
                  swarm_clock_graph_state,ba_stream_host_state,ba_audio_connection_stats,ba_audio_handler_state]).
-define(SPEAKER_COUNTERS,[<<"ssrc">>,<<"packets">>,<<"late">>,<<"late_share">>,<<"missing_frames">>,<<"jumps">>,
                          <<"longest_run_ms">>,<<"retry_requests">>,<<"recovered">>,<<"standby_recovered">>,
                          <<"primary_changes">>]).
-define(CAPTURE_COUNTERS,[<<"ssrc">>,<<"sent">>,<<"send_errors">>,<<"overruns">>,<<"jumps">>,<<"retransmits">>]).
%% A media endpoint as it travels; native holds the ?SENT counters of its connections.
-define(ENDPOINT,[<<"peer">>,<<"role">>,<<"attempt">>,<<"ssrc">>,<<"source_key">>,<<"open">>,<<"connected">>,<<"held">>]).
-define(SENT,[<<"audio_sent">>,<<"audio_send_errors">>]).

%% This Device's report, built when asked from the sections its parts publish
%% (never by calling them). Addresses are read when asked: the graph shows
%% them above each Device. Only an authorized Session has one.
snapshot() ->
    case swarm_published_state:get(swarm_membership_state,[status,state],none) of
        authorized ->
            Fields=lists:foldl(fun(Key,Acc) -> maps:merge(Acc,changed_fields(Key)) end,#{},?SECTIONS),
            Report=maps:fold(fun(K,remove,Acc) -> maps:remove(K,Acc);(K,V,Acc) -> Acc#{K => V} end,empty(),Fields),
            %% With the name in it, nobody has to ask each Device for it.
            {ok,maps:merge(needs(),Report#{<<"device_name">> => swarm_device_label:own(),<<"at_us">> => changed_at_us(),<<"addresses">> => addresses(),<<"build">> => build()})};
        _ -> {error,no_authorized_membership}
    end.
empty() ->
    #{<<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],
      <<"errors">> => [],<<"audio_measurements">> => #{},<<"audio">> => #{},
      <<"clock">> => #{<<"synchronized">> => false,<<"ntp_readings">> => 0}}.
%% The Response time this Device needs, while it measures one.
needs() ->
    case ba_response_time:own_timing() of #{delay_ms := Ms} -> #{<<"needs_ms">> => Ms};_ -> #{} end.

%% When a section last changed, as UTC: two reads with nothing new are equal.
changed_at_us() ->
    Times=[At || Key <- ?SECTIONS,{ok,#{observed_at_ms := At}} <- [swarm_published_state:read(Key)]],
    changed_at_us(Times).

%% Monotonic readings may all be negative. Only compare actual readings.
changed_at_us([]) -> erlang:system_time(microsecond);
changed_at_us(Times) ->
    erlang:convert_time_unit(lists:max(Times)+erlang:time_offset(millisecond),millisecond,microsecond).

%% This Device's usable IPv4 LAN addresses (the ones audio connections use).
addresses() ->
    lists:sublist([list_to_binary(inet:ntoa(A)) || {_,_,_,_}=A <- ba_stream_ice:interfaces()],4).

%% The code this Device runs, and when it started (UTC): a Device on an old
%% build, or not restarted since, is a common reason for odd readings.
build() ->
    #{<<"version">> => unicode:characters_to_binary(swarm_settings:app(build,"unknown")),
      <<"started_s">> => erlang:convert_time_unit(erlang:system_info(start_time)+erlang:time_offset(),native,second)}.

%% A publication changes only its own report fields. All reads below are
%% sections already in the Device mirror, never calls to operational owners.
changed_fields(swarm_membership_state) ->
    Status=case section(swarm_membership_state) of #{status := S} -> S;_ -> #{} end,
    #{<<"device">> => maps:get(id,Status,remove),<<"session">> => maps:get(session,Status,remove),
      <<"neighbours">> => maps:get(neighbours,Status,[])};
changed_fields(swarm_direct_path_state) ->
    #{<<"direct">> => lists:sort([Peer || {Peer,#{state := connected,neighbour := true}} <- maps:to_list(section(swarm_direct_path_state))])};
changed_fields(swarm_gossip_graph_state) ->
    G=section(swarm_gossip_graph_state),
    Traffic=case maps:find(transport,G) of {ok,T} -> wire(T);error -> remove end,
    #{<<"relayed">> => maps:get(relayed,G,[]),<<"gossip_transport">> => Traffic,
      <<"gossip_kinds">> => maps:get(kinds,G,remove),
      <<"gossip_scheduling">> => case maps:find(scheduling,G) of {ok,V} -> wire(V);error -> remove end,
      <<"gossip_synchronization">> => maps:get(synchronization,G,remove)};
changed_fields(ba_rating_state) ->
    #{<<"rating">> => case section(ba_rating_state) of R when map_size(R)>0 -> R;_ -> remove end};
changed_fields(swarm_clock_graph_state) ->
    #{<<"clock">> => maps:get(clock,section(swarm_clock_graph_state),#{<<"synchronized">> => false,<<"ntp_readings">> => 0})};
changed_fields(ba_stream_host_state) ->
    maps:merge(media_fields(),#{<<"audio_measurements">> => measurements()});
changed_fields(ba_audio_connection_stats) -> maps:merge(media_fields(),#{<<"audio">> => audio()});
changed_fields(ba_audio_handler_state) -> #{<<"audio">> => audio()};
changed_fields(_) -> unchanged.

section(Key) ->
    swarm_published_state:get(Key,[],#{}).
media_fields() ->
    Readings=ba_stream_host:published_connections(),
    {Native,Errors}=read_native(),
    #{<<"media">> => [wire(Row#{native => connection_counters(Row,Native)}) || Row <- Readings],<<"errors">> => Errors}.

%% Collected measurements travel with the node, newest first.
measurements() ->
    Audio=maps:from_list([{atom_to_binary(Name),[wire(E) || E <- History]} ||
        {Name,History} <- maps:to_list(ba_stream_host:published_measurements())]),
    Combined=maps:merge(Audio,swarm_join_history:measurements()),
    case map_size(Combined)=<8 of true -> Combined;false -> Audio end.

%% Current playback and capture counters with this Device's meters. The
%% engine pushes the counters every second; nothing here asks the engine.
audio() ->
    Counters=case engine_stats() of
        {ok,#{audio := #{callbacks := Callbacks,speakers := Speakers,captures := Captures}}=Stats} ->
            %% Sent counters outlive a capture, so on air is the engine's own record of it.
            #{<<"on_air">> => maps:get(on_air,Stats,false),<<"callbacks">> => Callbacks,<<"speakers">> => [maps:with(?SPEAKER_COUNTERS,wire(R)) || R <- Speakers],
              <<"captures">> => [maps:with(?CAPTURE_COUNTERS,wire(R)) || R <- Captures]};
        _ -> #{}
    end,
    Counters#{<<"levels">> => own_levels(),<<"heard_on_air">> => ba_stream_host:on_air_offers(ba_stream_host:published_snapshot())}.

read_native() ->
    case engine_stats() of
        none -> {#{},[]};
        {ok,#{connections := Rows}} -> {maps:from_list([{Conn,wire(Row)} || #{conn := Conn}=Row <- Rows]),[]};
        unavailable -> {#{},[<<"native_connections_unavailable">>]}
    end.

%% The running engine's latest push, if it is at most three seconds old.
engine_stats() ->
    case ba_stream_payload:engine() of
        undefined -> none;
        Engine ->
            case swarm_published_state:read(ba_audio_connection_stats) of
                {ok,#{value := #{engine := Engine}=Value,observed_at_ms := At}} ->
                    case erlang:monotonic_time(millisecond)-At=<3000 of
                        true -> {ok,Value};
                        false -> unavailable
                    end;
                _ -> unavailable
            end
    end.

connection_counters(Row,Native) ->
    [Counter || K <- [conn,old_conn], {ok,Conn} <- [maps:find(K,Row)],
        {ok,Counter} <- [maps:find(Conn,Native)]].

wire(Map) -> maps:from_list([{atom_to_binary(Key),swarm_json:value(Value)} || {Key,Value} <- maps:to_list(Map)]).

%% This Device's fresh meters, from its local graph section.
own_levels() ->
    {Audio,Elapsed}=case swarm_published_state:read(ba_audio_handler_state) of
        {ok,#{value := #{audio := Rows},observed_at_ms := At}} ->
            {Rows,max(0,erlang:monotonic_time(millisecond)-At)};
        _ -> {#{},0}
    end,
    maps:from_list([{atom_to_binary(Key),ba_meter:reported(Meter)} ||
        {Key,#{state := running,meter := Read}} <- maps:to_list(Audio),
        #{<<"meter_age_ms">> := _}=Meter <- [ba_meter:age(Read,Elapsed)]]).

%% ---- On the wire

%% The Monitor shares topology and bounded counters, without local engine IDs
%% or transport details beyond this Device's LAN addresses (which peers learn
%% from ICE anyway). The signed answer supplies the Session and Device.
report() ->
    {ok,Snap}=snapshot(),
    report(Snap).
report(#{<<"media">> := Media}=Snap) -> Snap#{<<"media">> := [endpoint(E) || E <- Media]}.
endpoint(#{<<"native">> := Native}=E) ->
    (maps:with(?ENDPOINT,E))#{<<"native">> => [maps:with(?SENT,N) || N <- Native]}.

%% One-shot graph reports repeat public IDs and metadata; compression reduces
%% the number of signed gossip blocks while retaining the same graph schema.
encode(Snapshot) ->
    Raw=swarm_cose:encode(maps:without([<<"device">>,<<"session">>],Snapshot)),
    Compressed=zlib:compress(Raw),
    case byte_size(Compressed)+1<byte_size(Raw) of true -> <<0,Compressed/binary>>;false -> Raw end.

%% A newer Device may report more than this build knows: leave that out and
%% keep the rest. What is known is checked in full, and one bad field refuses all.
decode(Data,Device,Session) ->
    try
        #{<<"at_us">> := _,<<"direct">> := _,<<"neighbours">> := _,<<"relayed">> := _,
          <<"media">> := _,<<"errors">> := _}=Report=known(fun field/2,swarm_cose:decode(inflate(Data))),
        {ok,Report#{<<"device">> => Device,<<"session">> => Session}}
    catch error:_ -> error end.

inflate(<<0,Compressed/binary>>) ->
    Z=zlib:open(),
    try ok=zlib:inflateInit(Z),inflate(Z,Compressed,0,[])
    after zlib:close(Z) end;
inflate(Data) -> Data.

inflate(Z,Input,Size,Chunks) ->
    {Status,Output}=zlib:safeInflate(Z,Input),
    Next=Size+iolist_size(Output),
    true=Next=<131072,
    case Status of
        finished -> iolist_to_binary(lists:reverse([Output|Chunks]));
        continue when Next=:=Size -> error(invalid_compressed_report);
        continue -> inflate(Z,<<>>,Next,[Output|Chunks])
    end.

known(Field,Map) ->
    maps:filtermap(fun(K,V) -> case Field(K,V) of unknown -> false;Known -> {true,Known} end end,Map).
check(true,Value) -> Value.

%% Every field of a report, once: what of it this build knows, checked.
%% Match a value in the body: one that fits no clause would count as unknown.
field(<<"at_us">>,At) -> check(counter(At) andalso At>0,At);
field(<<"needs_ms">>,Ms) -> check(counter(Ms),Ms);
field(<<"device_name">>,N) -> check(is_binary(N) andalso byte_size(N)>0 andalso byte_size(N)=<256 andalso is_list(unicode:characters_to_list(N)),N);
field(<<"direct">>,Ids) -> ids(Ids);
field(<<"neighbours">>,Ids) -> ids(Ids);
field(<<"relayed">>,Ids) -> ids(Ids);
field(<<"media">>,Rows) -> [begin E=endpoint(R),check(valid_endpoint(E),E) end || R <- Rows];
field(<<"errors">>,L) ->
    check(lists:all(fun(E) -> lists:member(E,[<<"media_worker_unavailable">>,<<"native_connections_unavailable">>]) end,L),L);
field(<<"audio">>,A) -> known(fun audio_field/2,A);
field(<<"audio_measurements">>,M) -> check(valid_measurements(M),M);
field(<<"clock">>,C0) ->
    #{<<"synchronized">> := Synced,<<"ntp_readings">> := N}=C=maps:with([<<"synchronized">>,<<"ntp_readings">>,<<"error">>],C0),
    Error=maps:get(<<"error">>,C,<<>>),
    check(is_boolean(Synced) andalso counter(N) andalso is_binary(Error) andalso byte_size(Error)=<64,C);
field(<<"gossip_transport">>,T0) ->
    T=maps:with([<<"sent">>,<<"received">>,<<"sent_bytes">>,<<"received_bytes">>,<<"send_errors">>,<<"started_at_ms">>],T0),
    check(map_size(T)=:=6 andalso counters(T),T);
field(<<"gossip_kinds">>,K) -> check(valid_kinds(K),K);
field(<<"gossip_scheduling">>,M) ->
    Fields=[<<"processed">>,<<"dropped">>,<<"expired">>,<<"report_waiting">>,<<"repair_waiting">>,<<"per_queue_limit">>,<<"max_age_ms">>],
    check(maps:without(Fields,M)=:=#{} andalso counters(M),M);
field(<<"gossip_synchronization">>,M) ->
    #{<<"peers">> := Rows,<<"omitted">> := N}=M,
    check(map_size(M)=:=2 andalso length(Rows)=<32 andalso counter(N) andalso lists:all(fun valid_synchronization/1,Rows),M);
field(<<"rating">>,R0) ->
    R=maps:with([<<"availability">>,<<"delay">>],R0),
    check(R=:=#{} orelse ba_rating:valid(R),R);
field(<<"addresses">>,L) ->
    check(length(L)=<4 andalso lists:all(fun(A) -> is_binary(A) andalso byte_size(A)=<15 andalso
        element(1,inet:parse_ipv4strict_address(binary_to_list(A)))=:=ok end,L),L);
field(<<"build">>,B0) ->
    #{<<"version">> := V,<<"started_s">> := At}=B=maps:with([<<"version">>,<<"started_s">>],B0),
    check(is_binary(V) andalso byte_size(V)=<64 andalso
        lists:all(fun(C) -> C>=32 andalso C=<126 end,binary_to_list(V)) andalso counter(At),B);
field(_,_) -> unknown.

audio_field(<<"on_air">>,B) -> check(is_boolean(B),B);
audio_field(<<"heard_on_air">>,Ids) -> check(length(Ids)=<16,ids(Ids));
audio_field(<<"callbacks">>,N) -> check(counter(N),N);
audio_field(<<"speakers">>,Rows) -> check(length(Rows)=<8,counter_rows(?SPEAKER_COUNTERS,Rows));
audio_field(<<"captures">>,Rows) -> check(length(Rows)=<4,counter_rows(?CAPTURE_COUNTERS,Rows));
audio_field(<<"levels">>,Levels) ->
    check(map_size(Levels)=<4,maps:map(fun(K,Meter) ->
        L=ba_meter:reported(Meter),check(is_binary(K) andalso lists:all(fun is_number/1,maps:values(L)),L) end,Levels));
audio_field(_,_) -> unknown.

ids(L) -> check(lists:all(fun(Id) -> swarm_hex:valid(Id,64) end,L),L).
counter(N) -> is_integer(N) andalso N>=0.
counters(Map) -> lists:all(fun counter/1,maps:values(Map)).
counter_rows(Fields,Rows) -> [begin R=maps:with(Fields,Row),check(counters(R),R) end || Row <- Rows].

valid_endpoint(#{<<"peer">> := Peer,<<"role">> := Role,<<"attempt">> := Attempt,<<"open">> := Open,
                 <<"connected">> := Connected,<<"held">> := Held,<<"native">> := Native}=E) ->
    Key=maps:get(<<"source_key">>,E,<<"none">>),
    is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128 andalso
    swarm_hex:valid(Peer,64) andalso swarm_hex:valid(Attempt,32) andalso
    lists:member(Role,[<<"provider">>,<<"receiver">>]) andalso
    is_boolean(Open) andalso is_boolean(Connected) andalso is_boolean(Held) andalso
    counter(maps:get(<<"ssrc">>,E,0)) andalso length(Native)=<2 andalso lists:all(fun counters/1,Native).

%% How far this Device and one peer agree on the Session's records.
valid_synchronization(#{<<"peer">> := Peer}=Row) ->
    Status=maps:get(<<"status">>,Row,<<"matching">>),
    Counts=maps:without([<<"peer">>,<<"status">>],Row),
    swarm_hex:valid(Peer,64) andalso lists:member(Status,[<<"matching">>,<<"repairing">>,<<"comparing">>]) andalso
    maps:without([<<"local_records">>,<<"last_compared_ms">>,<<"last_inventory_change_ms">>,<<"next_retry_ms">>,
        <<"last_attempt_ms">>,<<"last_match_ms">>,<<"last_missing_count">>,<<"rounds">>],Counts)=:=#{} andalso
    counters(Counts).

%% Per topic family, per action: [count, bytes]; names are short binaries.
valid_kinds(Kinds) ->
    Name=fun(N) -> is_binary(N) andalso byte_size(N)=<32 end,
    map_size(Kinds)=<16 andalso
    lists:all(fun({F,Actions}) -> Name(F) andalso map_size(Actions)=<12 andalso
        lists:all(fun({A,[N,B]}) -> Name(A) andalso counter(N) andalso counter(B) end,maps:to_list(Actions))
    end,maps:to_list(Kinds)).

valid_measurements(M) ->
    map_size(M)=<8 andalso lists:all(fun({Name,History}) ->
        is_binary(Name) andalso length(History)=<16 andalso
        lists:all(fun(#{<<"at_ms">> := _,<<"value">> := _}=E) -> map_size(E)=:=2 andalso counters(E) end,History)
    end,maps:to_list(M)).
