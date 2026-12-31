%% BEAM Audio enriches the network view with capabilities, timing and meters.
%% No audio subscription, hardware access or remote code execution.
-module(ba_monitor).
-behaviour(swarm_collection).
-behaviour(swarm_monitor).
-export([snapshot/1,configure/2,problem/0]).
-ifdef(TEST).
-export([reported_session/2]).
-endif.
-export([answer/1,encode/1,decode/3,valid_capabilities/1]).

%% What this Device answers a Session-wide collection (swarm_collection): its
%% graph report, or its name, with its capabilities for the Monitor.
%% The silent Device has no audio workers. Only report its runtime health.
problem() ->
    case maps:get(after_gossip,swarm_settings:component(runtime_children),[]) of
        [] ->
            #{lag := Lag,queue := Queue}=swarm_load:inputs(),
            case swarm_load:availability(Lag,Queue) of
                busy -> {<<"closer">>,#{<<"lag_ms">> => Lag,<<"queue">> => Queue}};
                _ -> {<<"ok">>,#{}}
            end;
        _ -> ba_audio_observer:problem()
    end.
answer(monitor_graph) -> ba_device_report:report();
answer(monitor) ->
    Caps=ba_session_device_handler:capabilities(false),
    #{<<"name">> => maps:get(<<"device_name">>,Caps),<<"capabilities">> => Caps}.
%% A graph report travels in blocks of these bytes.
encode(Report) -> ba_device_report:encode(Report).
decode(Data,Author,Session) -> ba_device_report:decode(Data,Author,Session).
%% A Monitor answer carries only the public capability fields.
valid_capabilities(Caps) -> ba_inspection:valid_public_capabilities(Caps).
configure(Device,Options) ->
    ok=ba_audio_diagnostics:validate_options(Options),
    #{device := Self}=ba_device_state:snapshot(),
    case Device of
        Self -> ba_audio_diagnostics:configure(Options);
        _ -> read_capabilities(Device,true)
    end.
snapshot(#{metrics := Metrics}=Options) when is_boolean(Metrics) ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    Idle=maps:get(<<"die_off_ms">>,Options,1000),Max=maps:get(<<"t_max_ms">>,Options,5000),
    GraphRead=case {maps:get(state,Session),maps:get(<<"full_graph">>,Options,false)} of
        {authorized,true} -> ba_connection_map:start_collect(Idle,Max);
        _ -> undefined
    end,
    ShowLevels=Metrics orelse maps:get(<<"levels">>,Options,false)=:=true,
    Limit=case maps:get(<<"peer_limit">>,Options,infinity) of
        Cap when is_integer(Cap),Cap>0 -> Cap;
        _ -> infinity
    end,
    {Peers,Present,CollectionError}=swarm_monitor:peers(Session,Self,Idle,Max,Limit,GraphRead),
    ReadRows=[local_row(Self,Metrics)|Peers],
    Graph=graph_fields(GraphRead,Session,Present),
    %% Meters arrive only with a collected graph: each Device reports its own.
    Rows=case {ShowLevels,Graph} of
        {true,#{graph := Collected}} ->
            Levels=ba_connection_map:reported_levels(Collected),
            [meter_row(Row,maps:get(Id,Levels,#{})) || #{id := Id}=Row <- ReadRows];
        _ -> ReadRows
    end,
    %% A collected report carries its Device's own figure, newer than gossip's.
    Reports=maps:merge(ba_response_time:delay_reports(),needs(Graph)),
    Privileges=case maps:get(state,Session) of
        authorized -> swarm_device_state:device_privileges();
        _ -> #{}
    end,
    Devices=[maps:merge(named(Row#{privileges => maps:get(Id,Privileges,[])}),maps:get(Id,Reports,#{}))
        || #{id := Id}=Row <- Rows],
    Base=(swarm_monitor:network(Session,CollectionError))#{version => maps:get(version,Local),session => reported_session(Session,Devices),device => Self,clock => maps:get(clock,Local),devices => Devices},
    maps:merge(Base,Graph).

needs(#{graph := #{devices := Devices}}) ->
    maps:from_list([{Id,#{reported_delay_ms => Ms,reported_delay_age_ms => 0}} ||
        {Id,#{<<"needs_ms">> := Ms}} <- maps:to_list(Devices)]);
needs(_) -> #{}.

%% The collection may hear a broadcaster before local gossip catches up.
reported_session(#{state := authorized}=Session,Devices) ->
    case lists:any(fun
        (#{capabilities := #{<<"audio">> := #{<<"broadcast">> := #{<<"state">> := <<"running">>}}}}) -> true;
        (_) -> false
    end,Devices) of
        true -> Session#{activity => on_air};
        false -> Session
    end;
reported_session(Session,_) -> Session.

graph_fields(undefined,#{state := authorized},_) ->
    try ba_connection_map:local() of
        {ok,#{stats := Stats}} -> #{graph_stats => Stats};
        _ -> #{graph_stats => null}
    catch exit:_ -> #{graph_stats => null} end;
graph_fields(undefined,_,_) -> #{graph_stats => null};
graph_fields(Ref,Session,Present) ->
    case ba_connection_map:finish_collect(Ref) of
        {ok,#{stats := Stats}=Graph} ->
            #{coverage := Coverage}=Full=ba_connection_map:with_presence(Graph,Present,maps:get(participants,Session,[])),
            #{graph_scope => session,graph => Full,graph_stats => Stats,graph_coverage => Coverage};
        {error,Why} -> #{graph_scope => session,graph_stats => null,graph_error => Why}
    end.
meter_row(Row,Levels) when map_size(Levels)=:=0 -> Row;
meter_row(Row,Levels) ->
    Caps=maps:get(capabilities,Row,#{}),Audio=maps:get(<<"audio">>,Caps,#{}),
    Updated=maps:fold(fun(Key,Level,Acc) ->
        Entry=maps:get(Key,Acc,#{<<"state">> => <<"observed">>}),
        Acc#{Key => maps:merge(Entry,Level#{<<"meter_stage">> => ba_meter:stage(Key)})}
    end,Audio,Levels),
    Row#{capabilities => Caps#{<<"audio">> => Updated}}.

named(Row) ->
    Caps=maps:get(capabilities,Row,#{}),
    case maps:get(<<"device_name">>,Caps,<<>>) of
        <<>> -> Row;Name -> Row#{name => Name}
    end.
local_row(Self,Metrics) ->
    case swarm_session_scope:whereis(ba_session_device_handler) of
        undefined -> #{id => Self,local => true,state => idle,name => swarm_device_label:local(Self)};
        _ -> #{id => Self,local => true,state => ok,capabilities => ba_session_device_handler:capabilities(Metrics)}
    end.
read_capabilities(Peer,Metrics) -> swarm_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => Metrics =/= false},6000).
