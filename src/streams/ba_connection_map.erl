%% Read-only, Session-scoped connection graphs. Snapshots contain public
%% Device IDs and bounded transport metadata. Both snapshots and graphs can
%% cross a JSON boundary without carrying worker state or credentials.
-module(ba_connection_map).
-export([local/0,snapshot/0,changed_fields/1,merge/1,statistics/1,report/0,decode_report/3]).
-export([session/0,session/1,partial/0,watched/2,start_collect/2,finish_collect/1,with_presence/3,encode_report/1,reported_levels/1]).
-ifdef(TEST).
-export([report/1,changed_at_us/1]).
-endif.
%% A speaker meter also tells its output's volume knob, when the OS does.
-define(METER,[<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"volume_pct">>,<<"volume_cdb">>,<<"muted">>]).
-define(REPORT,[<<"at_us">>,<<"direct">>,<<"neighbours">>,<<"relayed">>,<<"media">>,<<"errors">>,<<"audio_measurements">>,
                <<"audio">>,<<"clock">>,<<"gossip_transport">>,<<"gossip_kinds">>,<<"gossip_scheduling">>,<<"gossip_synchronization">>,<<"rating">>,<<"addresses">>,<<"build">>]).
%% The published sections a report is made of (changed_fields/1).
-define(SECTIONS,[ba_membership_state,ba_direct_path_state,ba_gossip_graph_state,ba_rating_state,
                  ba_clock_graph_state,ba_stream_host_state,ba_audio_connection_stats,ba_audio_handler_state]).
-define(SPEAKER_COUNTERS,[<<"ssrc">>,<<"packets">>,<<"late">>,<<"late_share">>,<<"missing_frames">>,<<"jumps">>,
                          <<"longest_run_ms">>,<<"retry_requests">>,<<"recovered">>,<<"standby_recovered">>,
                          <<"primary_changes">>]).
-define(CAPTURE_COUNTERS,[<<"ssrc">>,<<"sent">>,<<"send_errors">>,<<"overruns">>,<<"jumps">>,<<"retransmits">>]).

local() ->
    case snapshot() of
        {ok,Snapshot} ->
            {ok,Graph}=merge([Snapshot]),
            {ok,with_local_levels(Graph,maps:get(<<"device">>,Snapshot))};
        Error -> Error
    end.

session() -> collect_session(2000,10000,neighbours).

collect_session(Idle,Max,Limit) ->
    case ba_join:published() of
        #{session := #{state := authorized}=Status} ->
            Ref=start_collect(Idle,Max,Limit),
            case ba_quiescence:collect(devices,Idle,Max,case Limit of N when is_integer(N) -> N;_ -> infinity end) of
            {ok,Present} -> case finish_collect(Ref) of
                {ok,Graph} -> {ok,assemble(Graph,Present,Status)};
                Error -> Error
            end;
            Error ->
                {Pid,Monitor,_}=Ref,unlink(Pid),exit(Pid,kill),erlang:demonitor(Monitor,[flush]),Error
            end;
        _ -> {error,no_authorized_membership}
    end.

%% The graph of the collection now running, from the reports that have arrived;
%% asking changes nothing in the collection or on the network.
partial() ->
    case ba_join:published() of
        #{session := #{state := authorized}=Status} ->
            #{graph := Rows,devices := Present}=ba_quiescence:partial(),
            case merge([Snap || #{snapshot := Snap} <- Rows]) of
                {ok,Graph} -> {ok,assemble(Graph,Present,Status)};
                Error -> Error
            end;
        _ -> {error,no_authorized_membership}
    end.

%% The graph the Devices of a Watch (ba_watch) have reported so far, with this Device's own report;
%% asking again keeps the Watch going. Names are the caller's to add.
watched(Interval,Lease) ->
    case {ba_join:published(),snapshot()} of
        {#{session := #{state := authorized}=Status},{ok,#{<<"session">> := Session}=Own}} ->
            Reports=ba_watch:rows(ba_watch:ask(Interval,Lease,Session)),
            case merge([Own|[Report || {_,Report,_} <- Reports]]) of
                {ok,Graph} -> {ok,assemble(Graph,[],Status)};
                Error -> Error
            end;
        _ -> {error,no_authorized_membership}
    end.

assemble(Graph,Present,Status) ->
    Names=maps:from_list([{Id,Name} || #{id := Id,name := Name} <- Present]),
    {Public,_}=ba_authentication:identity(),
    with_local_levels(with_presence(Graph,Names,maps:get(participants,Status,[])),binary:encode_hex(Public)).

%% A caller can request a fixed collection window. Every call starts from
%% empty collector state; no Session-wide reports are retained between calls.
session({wait,Ms}) when is_integer(Ms),Ms>0,Ms=<120000 -> collect_session(Ms,Ms,infinity);
%% A caller with limited room (a UI) also bounds how many Devices may answer: the
%% request finishes at that many reports and later ones are dropped.
session({wait,Ms,Max}) when is_integer(Ms),Ms>0,Ms=<120000,is_integer(Max),Max>0 -> collect_session(Ms,Ms,Max).

%% Meters come only with collected reports (each Device's own), never gossip.
with_local_levels(#{neighbour_graph := #{nodes := Nodes},stream_graph := #{nodes := StreamNodes}}=Graph,Self) ->
    Own=own_levels(),
    Levels=reported_levels(Graph),
    Combined=case map_size(Own) of 0 -> Levels;_ -> Levels#{Self => Own} end,
    Graph#{node_levels => maps:with(Nodes++StreamNodes,Combined)}.

%% Each reporting Device's meters, as sampled when it answered.
reported_levels(Graph) ->
    maps:filter(fun(_,Levels) -> map_size(Levels)>0 end,
        maps:map(fun(_,Device) ->
            Audio=maps:get(<<"audio">>,Device,#{}),
            mark_late(maps:get(<<"levels">>,Audio,#{}),maps:get(<<"speakers">>,Audio,[]))
        end,maps:get(devices,Graph,#{}))).

%% A speaker that now gets more late packets than it plays is silent for that
%% reason: flag it so the monitor and UI say so instead of showing -96 dB.
mark_late(Levels,Speakers) ->
    case lists:any(fun(Speaker) -> maps:get(<<"late_share">>,Speaker,0)>50 end,Speakers) of
        true -> Levels#{<<"speaker">> => (maps:get(<<"speaker">>,Levels,#{}))#{<<"late">> => true}};
        false -> Levels
    end.

%% This Device's fresh meters (at most a second old), from its local graph section.
own_levels() ->
    {Audio,Age}=case ba_published_state:read(ba_audio_handler_state) of
        {ok,#{value := #{audio := Rows},observed_at_ms := At}} ->
            {Rows,max(0,erlang:monotonic_time(millisecond)-At)};
        _ -> {#{},0}
    end,
    maps:from_list([{atom_to_binary(Key),
        (maps:with(?METER,Meter))#{<<"meter_age_ms">> := MeterAge+Age}} ||
        {Key,#{state := running,meter := #{<<"meter_age_ms">> := MeterAge}=Meter}} <- maps:to_list(Audio),MeterAge+Age=<1000]).


%% Run the topology request alongside the caller's presence request.
%% Done when every Device a report names as a neighbour has reported too, else at Max.
start_collect(Idle,Max) -> start_collect(Idle,Max,neighbours).
start_collect(Idle,Max,Limit) ->
    Parent=self(),
    {Pid,Ref}=ba_session_scope:spawn_link_monitor(fun() ->
        Result=try ba_quiescence:collect(monitor_graph,Idle,Max,Limit)
               catch _:_ -> {error,connection_graph_unavailable} end,
        Parent!{connection_snapshots,self(),Result}
    end),
    {Pid,Ref,erlang:monotonic_time(millisecond)+Max+2000+ba_collection_limits:wait_ms()}.

finish_collect({Pid,Ref,Deadline}) ->
    receive
        {connection_snapshots,Pid,{ok,Rows}} ->
            unlink(Pid),erlang:demonitor(Ref,[flush]),
            merge([Snap || #{snapshot := Snap} <- Rows]);
        {connection_snapshots,Pid,{error,Reason}} ->
            unlink(Pid),erlang:demonitor(Ref,[flush]),{error,Reason};
        {'DOWN',Ref,process,_,_} -> {error,connection_graph_unavailable}
    after max(0,Deadline-erlang:monotonic_time(millisecond)) ->
        unlink(Pid),erlang:demonitor(Ref,[flush]),exit(Pid,kill),{error,timeout}
    end.

with_presence(#{devices := Devices,neighbour_graph := #{nodes := Neighbours}=NeighbourGraph,
                stream_graph := #{nodes := Streams}=StreamGraph}=Graph,Names,Known) ->
    Present=maps:keys(Names),
    Reported=maps:keys(Devices),
    Missing=lists:usort(Present++Known++Neighbours++Streams)--Reported,
    Graph#{names => Names,coverage => #{reported => length(Reported),missing => Missing,silent => silent(Missing)},
      neighbour_graph := NeighbourGraph#{nodes := lists:usort(Neighbours++Present)},
      stream_graph := StreamGraph#{nodes := lists:usort(Streams++Present)}}.

%% What this Device last heard of those that did not report, in seconds, or
%% null for never. connection: anything from it directly; messages: a Session
%% message it signed. A fresh connection with old messages means its audio and
%% network run while its Session does not answer.
silent([]) -> #{};
silent(Missing) ->
    Connection=ba_gossip_heard:heard(),Messages=ba_gossip_heard:authored(),
    Seconds=fun(Id,Ages) -> case Ages of #{Id := Ms} -> Ms div 1000; _ -> null end end,
    #{Id => #{connection_s => Seconds(Id,Connection),messages_s => Seconds(Id,Messages)} || Id <- Missing}.

%% The Monitor shares topology and bounded counters, without local engine IDs
%% or transport details beyond this Device's LAN addresses (which peers learn
%% from ICE anyway). The signed answer supplies the Session and Device.
report() ->
    {ok,Snap}=snapshot(),
    report(Snap).
report(Snap) ->
    Media=[(maps:with([<<"peer">>,<<"role">>,<<"attempt">>,<<"ssrc">>,<<"source_key">>,<<"open">>,<<"connected">>,<<"held">>],E))#{
        <<"native">> => [maps:with([<<"audio_sent">>,<<"audio_send_errors">>],N) || N <- Native]}
        || #{<<"native">> := Native}=E <- maps:get(<<"media">>,Snap)],
    Snap#{<<"media">> := Media}.

%% One-shot graph reports repeat public IDs and metadata; compression reduces
%% the number of signed gossip blocks while retaining the same graph schema.
encode_report(Snapshot) ->
    Raw=ba_cose:encode(maps:without([<<"device">>,<<"session">>],Snapshot)),
    Compressed=zlib:compress(Raw),
    case byte_size(Compressed)+1<byte_size(Raw) of true -> <<0,Compressed/binary>>;false -> Raw end.

decode_report(Data,Device,Session) ->
    try
        #{<<"at_us">> := At,<<"direct">> := Direct,<<"neighbours">> := Neighbours,<<"relayed">> := Relayed,
          <<"media">> := Media,<<"errors">> := Errors}=Report=known(ba_cose:decode(report_data(Data))),
        true=is_integer(At) andalso At>0,
        true=valid_build(maps:get(<<"build">>,Report,none)),
        true=valid_rating(maps:get(<<"rating">>,Report,#{})),
        true=valid_addresses(maps:get(<<"addresses">>,Report,[])),
        true=valid_traffic(maps:get(<<"gossip_transport">>,Report,undefined)),
        true=valid_kinds(maps:get(<<"gossip_kinds">>,Report,#{})),
        true=valid_scheduling(maps:get(<<"gossip_scheduling">>,Report,#{})),
        true=valid_synchronization(maps:get(<<"gossip_synchronization">>,Report,undefined)),
        true=valid_clock(maps:get(<<"clock">>,Report,#{<<"synchronized">> => false,<<"ntp_readings">> => 0})),
        true=valid_measurements(maps:get(<<"audio_measurements">>,Report,#{})),
        true=valid_audio(maps:get(<<"audio">>,Report,#{})),
        true=lists:all(fun(Id) -> ba_hex:valid(Id,64) end,Direct++Neighbours++Relayed),
        true=lists:all(fun(E) -> lists:member(E,[<<"media_worker_unavailable">>,<<"native_connections_unavailable">>]) end,Errors),
        true=lists:all(fun valid_endpoint/1,Media),
        {ok,Report#{<<"device">> => Device,<<"session">> => Session}}
    catch error:_ -> error end.

%% A newer Device may report more than this build knows: leave that out and
%% keep the rest. What is known is still checked in full.
known(Report) ->
    Rows=fun(Fields) -> fun(L) -> [maps:with(Fields,R) || R <- L] end end,
    Audio=#{<<"speakers">> => Rows(?SPEAKER_COUNTERS),<<"captures">> => Rows(?CAPTURE_COUNTERS),
            <<"levels">> => fun(L) -> maps:map(fun(_,M) -> maps:with(?METER,M) end,L) end},
    Only=fun(Fields) -> fun(M) -> maps:with(Fields,M) end end,
    Media=fun(E) -> narrow(maps:with([<<"peer">>,<<"role">>,<<"attempt">>,<<"ssrc">>,<<"source_key">>,<<"open">>,
                                      <<"connected">>,<<"held">>,<<"native">>],E),
                           #{<<"native">> => Rows([<<"audio_sent">>,<<"audio_send_errors">>])}) end,
    narrow(maps:with(?REPORT,Report),#{
        <<"media">> => fun(L) -> lists:map(Media,L) end,
        <<"rating">> => Only([<<"availability">>,<<"delay">>]),
        <<"build">> => Only([<<"version">>,<<"started_s">>]),
        <<"clock">> => Only([<<"synchronized">>,<<"ntp_readings">>,<<"error">>]),
        <<"gossip_transport">> => Only([<<"sent">>,<<"received">>,<<"sent_bytes">>,<<"received_bytes">>,
                                        <<"send_errors">>,<<"started_at_ms">>]),
        <<"audio">> => fun(A) -> narrow(maps:with([<<"on_air">>,<<"heard_on_air">>,<<"callbacks">>,<<"speakers">>,
                                                  <<"captures">>,<<"levels">>],A),Audio) end}).
narrow(Map,Parts) -> maps:map(fun(K,V) -> case Parts of #{K := F} -> F(V);_ -> V end end,Map).

report_data(<<0,Compressed/binary>>) ->
    Z=zlib:open(),
    try ok=zlib:inflateInit(Z),inflate_report(Z,Compressed,0,[])
    after zlib:close(Z) end;
report_data(Data) -> Data.

inflate_report(Z,Input,Size,Chunks) ->
    {Status,Output}=zlib:safeInflate(Z,Input),
    Next=Size+iolist_size(Output),
    true=Next=<131072,
    case Status of
        finished -> iolist_to_binary(lists:reverse([Output|Chunks]));
        continue when Next=:=Size -> error(invalid_compressed_report);
        continue -> inflate_report(Z,<<>>,Next,[Output|Chunks])
    end.

valid_endpoint(#{<<"peer">> := Peer,<<"role">> := Role,<<"attempt">> := Attempt,
                 <<"open">> := Open,<<"connected">> := Connected,<<"held">> := Held,<<"native">> := Native}=E) ->
    map_size(E)=:=7+maps:size(maps:with([<<"ssrc">>,<<"source_key">>],E)) andalso
    case maps:find(<<"source_key">>,E) of
        error -> true;
        {ok,Key} -> is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128
    end andalso
    ba_hex:valid(Peer,64) andalso ba_hex:valid(Attempt,32) andalso
    lists:member(Role,[<<"provider">>,<<"receiver">>]) andalso
    is_boolean(Open) andalso is_boolean(Connected) andalso is_boolean(Held) andalso
    valid_counter(maps:get(<<"ssrc">>,E,0)) andalso length(Native)=<2 andalso
    lists:all(fun(Counters) ->
        maps:with([<<"audio_sent">>,<<"audio_send_errors">>],Counters)=:=Counters andalso
        lists:all(fun valid_counter/1,maps:values(Counters))
    end,Native);
valid_endpoint(_) -> false.

valid_counter(N) -> is_integer(N) andalso N>=0.

valid_addresses(L) when is_list(L),length(L)=<4 ->
    lists:all(fun(A) -> is_binary(A) andalso byte_size(A)=<15 andalso
        element(1,inet:parse_ipv4strict_address(binary_to_list(A)))=:=ok end,L);
valid_addresses(_) -> false.

%% The code this Device runs, and when it started (UTC): a Device on an old
%% build, or not restarted since, is a common reason for odd readings.
build() ->
    #{<<"version">> => unicode:characters_to_binary(ba_settings:app(build,"unknown")),
      <<"started_s">> => erlang:convert_time_unit(erlang:system_info(start_time)+erlang:time_offset(),native,second)}.
valid_build(none) -> true;
valid_build(#{<<"version">> := V,<<"started_s">> := At}=B) ->
    map_size(B)=:=2 andalso is_binary(V) andalso byte_size(V)=<64 andalso
    lists:all(fun(C) -> C>=32 andalso C=<126 end,binary_to_list(V)) andalso valid_counter(At);
valid_build(_) -> false.

valid_synchronization(undefined) -> true;
valid_synchronization(#{<<"peers">> := Rows,<<"omitted">> := N}=M) when map_size(M)=:=2,is_list(Rows),length(Rows)=<32 ->
    is_integer(N) andalso N>=0 andalso lists:all(fun
        (#{<<"peer">> := Peer}=R) when map_size(R)=<10 ->
            ba_hex:valid(Peer,64) andalso lists:all(fun
                ({<<"peer">>,_}) -> true;
                ({<<"status">>,V}) -> V=:= <<"matching">> orelse V=:= <<"repairing">> orelse V=:= <<"comparing">>;
                ({K,V}) -> lists:member(K,[<<"local_records">>,<<"last_compared_ms">>,<<"last_inventory_change_ms">>,
                    <<"next_retry_ms">>,<<"last_attempt_ms">>,<<"last_match_ms">>,<<"last_missing_count">>,<<"rounds">>])
                    andalso is_integer(V) andalso V>=0
            end,maps:to_list(R));
        (_) -> false
    end,Rows);
valid_synchronization(_) -> false.

valid_scheduling(M) when is_map(M),map_size(M)=<7 ->
    lists:all(fun({K,V}) -> lists:member(K,[<<"processed">>,<<"dropped">>,<<"expired">>,
        <<"report_waiting">>,<<"repair_waiting">>,<<"per_queue_limit">>,<<"max_age_ms">>]) andalso
        is_integer(V) andalso V>=0 end,maps:to_list(M));
valid_scheduling(_) -> false.

valid_traffic(undefined) -> true;
valid_traffic(T) when is_map(T),map_size(T)=:=6 ->
    lists:all(fun(K) -> valid_counter(maps:get(K,T,-1)) end,
              [<<"sent">>,<<"received">>,<<"sent_bytes">>,<<"received_bytes">>,<<"send_errors">>,<<"started_at_ms">>]);
valid_traffic(_) -> false.

%% Per topic family, per action: [count, bytes]; names are short binaries.
valid_kinds(Kinds) when is_map(Kinds),map_size(Kinds)=<16 ->
    Name=fun(N) -> is_binary(N) andalso byte_size(N)=<32 end,
    lists:all(fun({F,Actions}) -> Name(F) andalso is_map(Actions) andalso map_size(Actions)=<12 andalso
        lists:all(fun({A,V}) -> Name(A) andalso case V of [N,B] -> valid_counter(N) andalso valid_counter(B);_ -> false end end,
                  maps:to_list(Actions)) end,maps:to_list(Kinds));
valid_kinds(_) -> false.

valid_clock(#{<<"synchronized">> := Synced,<<"ntp_readings">> := N}=C) ->
    is_boolean(Synced) andalso valid_counter(N) andalso
    case maps:find(<<"error">>,C) of
        error -> map_size(C)=:=2;
        {ok,E} -> map_size(C)=:=3 andalso is_binary(E) andalso byte_size(E)=<64
    end;
valid_clock(_) -> false.

valid_measurements(M) when is_map(M),map_size(M)=<8 ->
    lists:all(fun({Name,History}) ->
        is_binary(Name) andalso is_list(History) andalso length(History)=<16 andalso
        lists:all(fun(#{<<"at_ms">> := At,<<"value">> := V}=E) -> map_size(E)=:=2 andalso valid_counter(At) andalso valid_counter(V);
                     (_) -> false end,History)
    end,maps:to_list(M));
valid_measurements(_) -> false.

valid_audio(A) when is_map(A) ->
    Rows=fun(Key,Max,Fields) ->
        L=maps:get(Key,A,[]),
        is_list(L) andalso length(L)=<Max andalso lists:all(fun(R) ->
            is_map(R) andalso maps:with(Fields,R)=:=R andalso lists:all(fun valid_counter/1,maps:values(R))
        end,L)
    end,
    Levels=maps:get(<<"levels">>,A,#{}),
    Heard=maps:get(<<"heard_on_air">>,A,[]),
    maps:with([<<"on_air">>,<<"heard_on_air">>,<<"callbacks">>,<<"speakers">>,<<"captures">>,<<"levels">>],A)=:=A andalso
    is_boolean(maps:get(<<"on_air">>,A,false)) andalso
    is_list(Heard) andalso length(Heard)=<16 andalso lists:all(fun(Id) -> ba_hex:valid(Id,64) end,Heard) andalso
    valid_counter(maps:get(<<"callbacks">>,A,0)) andalso
    Rows(<<"speakers">>,8,?SPEAKER_COUNTERS) andalso
    Rows(<<"captures">>,4,?CAPTURE_COUNTERS) andalso
    is_map(Levels) andalso map_size(Levels)=<4 andalso lists:all(fun({K,L}) ->
        is_binary(K) andalso is_map(L) andalso maps:with(?METER,L)=:=L andalso
        lists:all(fun is_number/1,maps:values(L))
    end,maps:to_list(Levels));
valid_audio(_) -> false.

%% This Device's report, built when asked from the sections its parts publish
%% (never by calling them). Addresses are read when asked: the graph shows
%% them above each Device. Only an authorized Session has one.
snapshot() ->
    case ba_published_state:get(ba_membership_state,[status,state],none) of
        authorized ->
            Fields=lists:foldl(fun(Key,Acc) -> maps:merge(Acc,changed_fields(Key)) end,#{},?SECTIONS),
            Report=maps:fold(fun(K,remove,Acc) -> maps:remove(K,Acc);(K,V,Acc) -> Acc#{K => V} end,empty(),Fields),
            {ok,Report#{<<"at_us">> => changed_at_us(),<<"addresses">> => addresses(),<<"build">> => build()}};
        _ -> {error,no_authorized_membership}
    end.
empty() ->
    #{<<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],
      <<"errors">> => [],<<"audio_measurements">> => #{},<<"audio">> => #{},
      <<"clock">> => #{<<"synchronized">> => false,<<"ntp_readings">> => 0}}.
%% When a section last changed, as UTC: two reads with nothing new are equal.
changed_at_us() ->
    Times=[At || Key <- ?SECTIONS,{ok,#{observed_at_ms := At}} <- [ba_published_state:read(Key)]],
    changed_at_us(Times).

%% Monotonic readings may all be negative. Only compare actual readings.
changed_at_us([]) -> erlang:system_time(microsecond);
changed_at_us(Times) ->
    erlang:convert_time_unit(lists:max(Times)+erlang:time_offset(millisecond),millisecond,microsecond).

%% This Device's usable IPv4 LAN addresses (the ones audio connections use).
addresses() ->
    lists:sublist([list_to_binary(inet:ntoa(A)) || {_,_,_,_}=A <- ba_stream_ice:interfaces()],4).

%% A publication changes only its own report fields. All reads below are
%% sections already in the Device mirror, never calls to operational owners.
changed_fields(ba_membership_state) ->
    Status=case section(ba_membership_state) of #{status := S} -> S;_ -> #{} end,
    #{<<"device">> => maps:get(id,Status,remove),<<"session">> => maps:get(session,Status,remove),
      <<"neighbours">> => maps:get(neighbours,Status,[])};
changed_fields(ba_direct_path_state) ->
    #{<<"direct">> => lists:sort([Peer || {Peer,#{state := connected,neighbour := true}} <- maps:to_list(section(ba_direct_path_state))])};
changed_fields(ba_gossip_graph_state) ->
    G=section(ba_gossip_graph_state),
    Traffic=case maps:find(transport,G) of {ok,T} -> wire(T);error -> remove end,
    #{<<"relayed">> => maps:get(relayed,G,[]),<<"gossip_transport">> => Traffic,
      <<"gossip_kinds">> => maps:get(kinds,G,remove),
      <<"gossip_scheduling">> => case maps:find(scheduling,G) of {ok,V} -> wire(V);error -> remove end,
      <<"gossip_synchronization">> => maps:get(synchronization,G,remove)};
changed_fields(ba_rating_state) ->
    #{<<"rating">> => case section(ba_rating_state) of R when map_size(R)>0 -> R;_ -> remove end};
changed_fields(ba_clock_graph_state) ->
    #{<<"clock">> => maps:get(clock,section(ba_clock_graph_state),#{<<"synchronized">> => false,<<"ntp_readings">> => 0})};
changed_fields(ba_stream_host_state) ->
    maps:merge(media_fields(),#{<<"audio_measurements">> => measurements()});
changed_fields(ba_audio_connection_stats) -> maps:merge(media_fields(),#{<<"audio">> => audio()});
changed_fields(ba_audio_handler_state) -> #{<<"audio">> => audio()};
changed_fields(_) -> unchanged.

section(Key) ->
    ba_published_state:get(Key,[],#{}).
media_fields() ->
    Readings=ba_stream_host:published_connections(),
    {Native,Errors}=read_native(),
    #{<<"media">> => [wire(Row#{native => connection_counters(Row,Native)}) || Row <- Readings],<<"errors">> => Errors}.

%% Collected measurements travel with the node, newest first.
measurements() ->
    Audio=maps:from_list([{atom_to_binary(Name),[wire(E) || E <- History]} ||
        {Name,History} <- maps:to_list(ba_stream_host:published_measurements())]),
    Combined=maps:merge(Audio,ba_join_history:measurements()),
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
            case ba_published_state:read(ba_audio_connection_stats) of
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

wire(Map) -> maps:from_list([{atom_to_binary(Key),wire_value(Value)} || {Key,Value} <- maps:to_list(Map)]).
wire_value(Value) when is_atom(Value),Value=/=true,Value=/=false -> atom_to_binary(Value);
wire_value(Value) -> Value.

%% The caller supplies one snapshot per responding Device. A graph may show
%% an endpoint that was reported only by another Device.
merge([#{<<"session">> := Session}|_]=Snapshots) ->
    case lists:all(fun(#{<<"session">> := Id}) -> Id=:=Session end,Snapshots) of
        true -> {ok,graph(Session,Snapshots)};
        false -> {error,mixed_sessions}
    end;
merge([]) -> {error,no_connection_snapshots}.

graph(Session,Snapshots) ->
    {Devices,Neighbours,Media}=lists:foldl(fun add_snapshot/2,{#{},#{},#{}},Snapshots),
    NeighbourEdges=[#{a => A,b => B,reported_by => lists:usort([D || {D,_} <- Reports]),
                      route => neighbour_route(Reports)}
                    || {{A,B},Reports} <- lists:sort(maps:to_list(Neighbours))],
    StreamEdges=[stream_edge(Key,Endpoints) || {Key,Endpoints} <- lists:sort(maps:to_list(Media))],
    Nodes=maps:keys(Devices),
    #{session => Session,devices => Devices,join_graph => ba_join_metrics:from_reports(Session,Devices),
      neighbour_graph => #{nodes => lists:usort(Nodes++[D || {A,B} <- maps:keys(Neighbours),D <- [A,B]]),
                           edges => NeighbourEdges},
      stream_graph => #{nodes => lists:usort(Nodes++[D || {A,B,_} <- maps:keys(Media),D <- [A,B]]),
                        edges => StreamEdges},
      stats => maps:merge(statistics(NeighbourEdges,StreamEdges),traffic_totals(Devices))}.

traffic_totals(Devices) ->
    Rows=[T || #{<<"gossip_transport">> := T} <- maps:values(Devices)],
    Sum=fun(Key) -> lists:sum([maps:get(Key,T) || T <- Rows]) end,
    #{gossip_reporting_devices => length(Rows),gossip_sent => Sum(<<"sent">>),gossip_received => Sum(<<"received">>),
      gossip_kinds => kind_totals(Devices),ratings => rating_totals(Devices)}.

%% How many Devices rate each way: #{<<"delay">> => #{<<"slow">> => 3, ...}, <<"availability">> => ...}.
rating_totals(Devices) ->
    Wires=[W || #{<<"rating">> := W} <- maps:values(Devices)],
    Count=fun(Kind) -> lists:foldl(fun(Word,Acc) -> maps:update_with(atom_to_binary(Word),fun(N) -> N+1 end,1,Acc) end,#{},
                                   [Word || W <- Wires,#{Kind := Word} <- [ba_rating:words(W)]]) end,
    #{<<"delay">> => Count(delay),<<"availability">> => Count(availability)}.

valid_rating(Rating) -> Rating=:=#{} orelse ba_rating:valid(Rating).

%% Sum every Device's [count, bytes] per topic family and action.
kind_totals(Devices) ->
    Add=fun(_,[N1,B1],[N2,B2]) -> [N1+N2,B1+B2] end,
    lists:foldl(fun(Kinds,Sum) -> maps:merge_with(fun(_,A,B) -> maps:merge_with(Add,A,B) end,Sum,Kinds) end,
                #{},[K || #{<<"gossip_kinds">> := K} <- maps:values(Devices)]).

%% The console can also summarize a graph from a running Device whose
%% version predates the statistics field in the JSON reply.
statistics(#{<<"neighbour_graph">> := #{<<"edges">> := Neighbours},
             <<"stream_graph">> := #{<<"edges">> := Streams}}=Graph) ->
    maps:merge(statistics([edge_fields(E,[a,b,route]) || E <- Neighbours],
               [edge_fields(E,[provider,listener,open,held,provider_endpoint,receiver_endpoint]) || E <- Streams]),
               traffic_totals(maps:get(<<"devices">>,Graph,#{}))).

edge_fields(Edge,Keys) ->
    maps:from_list([{Key,Value} || Key <- Keys,{ok,Value} <- [maps:find(atom_to_binary(Key),Edge)]]).

statistics(Neighbours,Streams) ->
    Open=[E || #{open := true}=E <- Streams],
    Observed=[E || #{provider_endpoint := P,receiver_endpoint := R}=E <- Streams,
        open_endpoint(P) orelse open_endpoint(R)],
    NeighbourPairs=[{A,B} || #{a := A,b := B}=E <- Neighbours,A=/=B,
        lists:member(maps:get(route,E,direct),[direct,<<"direct">>])],
    %% Keep independent publications apart. A held path is available as
    %% standby and does not contribute to the active media path lengths.
    ByStream=lists:foldl(fun(#{provider := A,listener := B,held := Held,provider_endpoint := P},Acc) ->
        case {Held,open_endpoint(P),P} of
            {false,true,#{<<"ssrc">> := Ssrc}} -> maps:update_with(Ssrc,fun(Pairs) -> [{A,B}|Pairs] end,[{A,B}],Acc);
            _ -> Acc
        end
    end,#{},Observed),
    #{neighbour_connections => length([E || E <- Neighbours,
            not lists:member(maps:get(route,E,direct),[missing,<<"missing">>])]),
      stream_connections => length(Streams),
      open_streams => length(Open),observed_open_streams => length(Observed),
      held_streams => length([E || #{held := true}=E <- Open]),
      observed_held_streams => length([E || #{held := true,provider_endpoint := P}=E <- Observed,open_endpoint(P)]),
      neighbour_path_nodes => path_nodes([NeighbourPairs++[{B,A} || {A,B} <- NeighbourPairs]]),
      active_stream_path_nodes => path_nodes(maps:values(ByStream))}.

%% Shortest reachable paths count both endpoints. Walking breadth-first
%% prevents loops from inflating the result and omits disconnected pairs.
path_nodes(Graphs) ->
    Maxima=lists:append([distances(Pairs) || Pairs <- Graphs]),
    case Maxima of [] -> null;_ -> #{min => 2,max => lists:max(Maxima)} end.

distances(Pairs) ->
    Graph=lists:foldl(fun({From,To},Acc) ->
        maps:update_with(From,fun(Ns) -> [To|Ns] end,[To],Acc)
    end,#{},[{From,To} || {From,To} <- Pairs,From=/=To]),
    [furthest([From],#{From => true},1,Graph) || From <- maps:keys(Graph)].

furthest(Front,Seen,Nodes,Graph) ->
    Next=lists:usort([N || From <- Front,N <- maps:get(From,Graph,[]),not maps:is_key(N,Seen)]),
    case Next of
        [] -> Nodes;
        _ -> furthest(Next,maps:merge(Seen,maps:from_keys(Next,true)),Nodes+1,Graph)
    end.

add_snapshot(#{<<"device">> := Device,<<"direct">> := Direct,<<"media">> := Workers}=Snapshot,
        {Devices,Neighbours,Media}) ->
    Relayed=maps:get(<<"relayed">>,Snapshot,[]),
    Missing=maps:get(<<"neighbours">>,Snapshot,[])--lists:usort(Direct++Relayed),
    NextNeighbours=lists:foldl(fun({Peer,Route},Acc) ->
        Pair={min(Device,Peer),max(Device,Peer)},
        Report={Device,Route},
        maps:update_with(Pair,fun(Reported) -> [Report|Reported] end,[Report],Acc)
    end,Neighbours,[{P,direct} || P <- Direct]++[{P,server} || P <- Relayed--Direct]++
        [{P,missing} || P <- Missing]),
    NextMedia=lists:foldl(fun(Worker,Acc) -> add_endpoint(Device,Worker,Acc) end,Media,Workers),
    {Devices#{Device => maps:with([<<"at_us">>,<<"neighbours">>,<<"errors">>,<<"audio_measurements">>,<<"audio">>,<<"clock">>,<<"gossip_transport">>,<<"gossip_kinds">>,<<"gossip_scheduling">>,<<"gossip_synchronization">>,<<"rating">>,<<"addresses">>,<<"build">>],Snapshot)},
     NextNeighbours,NextMedia}.

neighbour_route(Reports) ->
    case [Route || Route <- [direct,server],lists:keymember(Route,2,Reports)] of
        [Best|_] -> Best;
        [] -> missing
    end.

add_endpoint(Device,#{<<"peer">> := Peer,<<"role">> := Role,<<"attempt">> := Attempt}=Endpoint,Media) ->
    Key=case Role of
        <<"provider">> -> {Device,Peer,Attempt};
        <<"receiver">> -> {Peer,Device,Attempt}
    end,
    Endpoints=maps:get(Key,Media,#{}),
    Media#{Key => Endpoints#{Role => Endpoint}}.

stream_edge({Provider,Listener,Attempt},Endpoints) ->
    From=maps:get(<<"provider">>,Endpoints,null),
    To=maps:get(<<"receiver">>,Endpoints,null),
    {Held,Sent,Errors}=case From of
        #{<<"held">> := H,<<"native">> := Rows} ->
            {H,lists:sum([N || #{<<"audio_sent">> := N} <- Rows]),
               lists:sum([N || #{<<"audio_send_errors">> := N} <- Rows])};
        null -> {null,0,0}
    end,
    #{provider => Provider,listener => Listener,attempt => Attempt,
      open => open_endpoint(From) andalso open_endpoint(To),held => Held,
      audio_sent => Sent,audio_send_errors => Errors,provider_endpoint => From,receiver_endpoint => To}.

open_endpoint(#{<<"open">> := true,<<"connected">> := true,<<"native">> := [_|_]}) -> true;
open_endpoint(_) -> false.
