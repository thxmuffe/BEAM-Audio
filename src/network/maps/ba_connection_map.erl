%% Read-only, Session-scoped connection graphs. Snapshots contain public
%% Device IDs and bounded transport metadata. Both snapshots and graphs can
%% cross a JSON boundary without carrying worker state or credentials.
-module(ba_connection_map).
-export([local/0,snapshot/0,merge/1]).

local() ->
    case snapshot() of
        {ok,Snapshot} -> merge([Snapshot]);
        Error -> Error
    end.

snapshot() ->
    case ba_session:current() of
        {ok,#{session := Session,neighbours := Neighbours}} ->
            {Public,_}=ba_authentication:identity(),
            At=erlang:system_time(microsecond),
            Direct=lists:usort(ba_direct_path:connected()),
            Readings=[read_media(Pid) || Pid <- ba_audio_sup:media()],
            {Native,Errors}=read_native(),
            Media=[wire(Row#{native => connection_counters(Row,Native)}) || {ok,Row} <- Readings],
            {ok,#{<<"device">> => binary:encode_hex(Public),<<"session">> => Session,<<"at_us">> => At,
                  <<"neighbours">> => Neighbours,<<"direct">> => Direct,<<"media">> => Media,
                  <<"errors">> => Errors++[Reason || {error,Reason} <- Readings]}};
        {error,Reason} -> {error,Reason}
    end.

read_media(Pid) ->
    try {ok,ba_media_session:connection(Pid)}
    catch exit:_ -> {error,<<"media_worker_unavailable">>} end.

read_native() ->
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> {#{},[]};
        Engine ->
            try ba_audio_engine:command(Engine,#{op => connection_stats},500) of
                {ok,#{connections := Rows}} ->
                    {maps:from_list([{Conn,wire(Row)} || #{conn := Conn}=Row <- Rows]),[]};
                _ -> {#{},[<<"native_connections_unavailable">>]}
            catch exit:_ -> {#{},[<<"native_connections_unavailable">>]} end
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
    NeighbourEdges=[#{a => A,b => B,reported_by => lists:usort(Reporters)}
                    || {{A,B},Reporters} <- lists:sort(maps:to_list(Neighbours))],
    StreamEdges=[stream_edge(Key,Endpoints) || {Key,Endpoints} <- lists:sort(maps:to_list(Media))],
    Nodes=maps:keys(Devices),
    #{session => Session,devices => Devices,
      neighbour_graph => #{nodes => lists:usort(Nodes++[D || {A,B} <- maps:keys(Neighbours),D <- [A,B]]),
                           edges => NeighbourEdges},
      stream_graph => #{nodes => lists:usort(Nodes++[D || {A,B,_} <- maps:keys(Media),D <- [A,B]]),
                        edges => StreamEdges}}.

add_snapshot(#{<<"device">> := Device,<<"direct">> := Direct,<<"media">> := Workers}=Snapshot,
        {Devices,Neighbours,Media}) ->
    NextNeighbours=lists:foldl(fun(Peer,Acc) ->
        Pair={min(Device,Peer),max(Device,Peer)},
        maps:update_with(Pair,fun(Reported) -> [Device|Reported] end,[Device],Acc)
    end,Neighbours,Direct),
    NextMedia=lists:foldl(fun(Worker,Acc) -> add_endpoint(Device,Worker,Acc) end,Media,Workers),
    {Devices#{Device => maps:with([<<"at_us">>,<<"neighbours">>,<<"errors">>],Snapshot)},
     NextNeighbours,NextMedia}.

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
