%% Session observation: public Device capabilities via Quiescence gossip.
%% No audio subscription, hardware access or remote code execution.
-module(ba_monitor).
-export([snapshot/1,configure/2]).
-ifdef(TEST).
-export([reported_session/2]).
-endif.
-export([answer/1,encode/1,decode/3,valid_capabilities/1]).

%% What this Device answers a Session-wide collection (ba_quiescence): its
%% graph report, or its name, with its capabilities for the Monitor.
answer(monitor_graph) -> ba_connection_map:report();
answer(Kind) ->
    Caps=ba_session_device_handler:capabilities(false),
    Name=maps:get(<<"device_name">>,Caps),
    case Kind of
        devices -> #{<<"name">> => Name};
        monitor -> #{<<"name">> => Name,<<"capabilities">> => Caps}
    end.
%% A graph report travels in blocks of these bytes.
encode(Report) -> ba_connection_map:encode_report(Report).
decode(Data,Author,Session) -> ba_connection_map:decode_report(Data,Author,Session).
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
    {ReadRows,Present,CollectionError}=case maps:get(state,Session) of
        authorized ->
            case ba_quiescence:collect(monitor,Idle,Max,
                case GraphRead of undefined -> reply_limit(Limit);_ -> infinity end) of
                {ok,Replies} ->
                    Heard=maps:from_list([{maps:get(id,Row),Row#{state => ok}} || Row <- Replies]),
                    Peers=lists:sort(maps:keys(Heard))--[Self],
                    Names=maps:from_list([{Id,Name} || #{id := Id,name := Name} <- Replies]),
                    {[local_row(Self,Metrics)|[maps:get(Id,Heard) || Id <- take(Limit,Peers)]],Names,null};
                {error,Why} -> {[local_row(Self,Metrics)],#{},Why}
            end;
        _ -> {[local_row(Self,Metrics)],#{},null}
    end,
    Graph=graph_fields(GraphRead,Session,Present),
    %% Meters arrive only with a collected graph: each Device reports its own.
    Rows=case {ShowLevels,Graph} of
        {true,#{graph := Collected}} ->
            Levels=ba_connection_map:reported_levels(Collected),
            [meter_row(Row,maps:get(Id,Levels,#{})) || #{id := Id}=Row <- ReadRows];
        _ -> ReadRows
    end,
    Reports=ba_response_time:delay_reports(),
    Privileges=case maps:get(state,Session) of
        authorized -> ba_device_state:device_privileges();
        _ -> #{}
    end,
    Devices=[maps:merge(named(Row#{privileges => maps:get(Id,Privileges,[])}),maps:get(Id,Reports,#{}))
        || #{id := Id}=Row <- Rows],
    Base=#{version => maps:get(version,Local),session => reported_session(Session,Devices),device => Self,clock => maps:get(clock,Local),devices => Devices,
      recent_gossip => ba_gossip_heard:recent_trace(),gossip_stats => ba_gossip_heard:trace_stats(),collection_limits => ba_collection_limits:status(),collection_error => CollectionError,gossip_transport => ba_gossip_heard:transport_stats(),
      state => maps:get(state,Session),observed_at_ms => erlang:system_time(millisecond)},
    maps:merge(Base,Graph).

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
reply_limit(infinity) -> infinity;
reply_limit(Limit) -> Limit+1.

take(infinity,Rows) -> Rows;
take(Limit,Rows) -> lists:sublist(Rows,Limit).

meter_row(Row,Levels) when map_size(Levels)=:=0 -> Row;
meter_row(Row,Levels) ->
    Caps=maps:get(capabilities,Row,#{}),Audio=maps:get(<<"audio">>,Caps,#{}),
    Updated=maps:fold(fun(Key,Level,Acc) ->
        Entry=maps:get(Key,Acc,#{<<"state">> => <<"observed">>}),
        Stage=case Key of <<"speaker">> -> <<"output_submitted">>;_ -> <<"capture">> end,
        Acc#{Key => maps:merge(Entry,Level#{<<"meter_stage">> => Stage})}
    end,Audio,Levels),
    Row#{capabilities => Caps#{<<"audio">> => Updated}}.

named(Row) ->
    Caps=maps:get(capabilities,Row,#{}),
    case maps:get(<<"device_name">>,Caps,<<>>) of
        <<>> -> Row;Name -> Row#{name => Name}
    end.
local_row(Self,Metrics) ->
    case ba_session_scope:whereis(ba_session_device_handler) of
        undefined -> #{id => Self,local => true,state => idle,name => ba_device_label:local(Self)};
        _ -> #{id => Self,local => true,state => ok,capabilities => ba_session_device_handler:capabilities(Metrics)}
    end.
read_capabilities(Peer,Metrics) -> ba_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => Metrics =/= false},6000).
