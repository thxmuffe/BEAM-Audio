%% Read-only, Session-scoped connection graphs: what one or more Devices report
%% (ba_device_report), put together. A graph can cross a JSON boundary without
%% carrying worker state or credentials.
-module(ba_connection_map).
-export([local/0,merge/1,statistics/1]).
-export([session/0,session/1,partial/0,watched/2,start_collect/2,finish_collect/1,with_presence/3,reported_levels/1]).

local() ->
    case ba_device_report:snapshot() of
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
    case {ba_join:published(),ba_device_report:snapshot()} of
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
    Own=ba_device_report:own_levels(),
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
    {Devices#{Device => maps:without([<<"device">>,<<"session">>,<<"direct">>,<<"relayed">>,<<"media">>],Snapshot)},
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
