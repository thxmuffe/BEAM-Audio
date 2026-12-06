%% Session observation: public Device capabilities via Quiescence gossip.
%% No audio subscription, hardware access or remote code execution.
-module(ba_monitor).
-export([snapshot/1,configure/2]).
configure(Device,Options) ->
    ok=ba_audio_diagnostics:validate_options(Options),
    #{device := Self}=ba_device_state:snapshot(),
    case Device of
        Self -> ba_audio_diagnostics:configure(Options);
        _ -> read_capabilities(Device,true)
    end.
snapshot(#{<<"follow">> := true,metrics := Metrics}) ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    Reports=case maps:get(state,Session) of authorized -> ba_monitor_stream:follow();_ -> #{} end,
    Rows=[local_row(Self,Metrics)|[#{id => Id,state => reported,reported_at_ms => Revision div 1000,
        name => maps:get(<<"device_name">>,Caps),capabilities => Caps} ||
        {Id,#{capabilities := Caps,revision := Revision}} <- lists:sort(maps:to_list(Reports)),Id=/=Self]],
    Now=erlang:system_time(millisecond),
    Levels=maps:map(fun(_,#{levels := L,received_at_ms := At}) ->
        maps:map(fun(_,Level) -> Level#{<<"meter_age_ms">> := maps:get(<<"meter_age_ms">>,Level)+max(0,Now-At)} end,L)
    end,Reports),
    Delays=ba_response_time:delay_reports(),Privileges=ba_device_state:device_privileges(),
    Devices=[maps:merge(meter_row(Row#{privileges => maps:get(Id,Privileges,[])},maps:get(Id,Levels,#{})),
        maps:get(Id,Delays,#{})) || #{id := Id}=Row <- Rows],
    Graph=case ba_connection_map:reported(Reports,maps:get(neighbours,Session,[])) of
        {ok,Full} ->
            #{graph_scope => session,graph => Full,graph_stats => maps:get(stats,Full),
              graph_coverage => maps:get(coverage,Full),graph_mode => last_reported};
        _ -> #{graph_scope => session,graph_stats => null}
    end,
    maps:merge(#{session => Session,device => Self,clock => maps:get(clock,Local),devices => Devices,
        recent_gossip => ba_gossip:recent_trace(),gossip_stats => ba_gossip:trace_stats(),
        state => maps:get(state,Session),observed_at_ms => erlang:system_time(millisecond)},Graph);
snapshot(#{metrics := Metrics}=Options) when is_boolean(Metrics) ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    Idle=maps:get(<<"die_off_ms">>,Options,2000),Max=maps:get(<<"t_max_ms">>,Options,10000),
    GraphRead=case {maps:get(state,Session),maps:get(<<"full_graph">>,Options,false)} of
        {authorized,true} ->
            ba_connection_map:start_collect(Idle,Max,maps:get(members,Session,[])++maps:get(participants,Session,[]));
        _ -> undefined
    end,
    ShowLevels=Metrics orelse maps:get(<<"levels">>,Options,false)=:=true,
    case ShowLevels andalso maps:get(state,Session)=:=authorized of
        true -> ba_audio_observer:request_levels();
        false -> ok
    end,
    Limit=case maps:get(<<"peer_limit">>,Options,infinity) of
        Cap when is_integer(Cap),Cap>0 -> Cap;
        _ -> infinity
    end,
    {ReadRows,Present}=case maps:get(state,Session) of
        authorized ->
            {ok,Replies}=ba_quiescence:collect(<<"monitor">>,Idle,Max,
                case GraphRead of undefined -> reply_limit(Limit);_ -> infinity end),
            Heard=maps:from_list([{maps:get(id,Row),Row#{state => ok}} || Row <- Replies]),
            Known=lists:usort(maps:get(members,Session,[])++maps:get(participants,Session,[])),
            Peers=(lists:sort(maps:keys(Heard))--[Self])++[Id || Id <- Known,Id=/=Self,not is_map_key(Id,Heard)],
            Names=maps:from_list([{Id,Name} || #{id := Id,name := Name} <- Replies]),
            {[local_row(Self,Metrics)|[maps:get(Id,Heard,#{id => Id,state => timeout}) || Id <- take(Limit,Peers)]],Names};
        _ -> {[local_row(Self,Metrics)],#{}}
    end,
    Rows=case ShowLevels of
        true ->
            Levels=ba_audio_observer:session_levels(),
            Existing=maps:from_keys([maps:get(id,Row) || Row <- ReadRows],true),
            Extra=[#{id => Id,state => observed} || Id <- lists:sort(maps:keys(Levels)),not is_map_key(Id,Existing)],
            [LocalRow|PeerRows]=ReadRows++Extra,
            [meter_row(Row,maps:get(Id,Levels,#{})) || #{id := Id}=Row <- [LocalRow|take(Limit,PeerRows)]];
        false -> ReadRows
    end,
    Reports=ba_response_time:delay_reports(),
    Privileges=case maps:get(state,Session) of
        authorized -> ba_device_state:device_privileges();
        _ -> #{}
    end,
    Devices=[maps:merge(named(Row#{privileges => maps:get(Id,Privileges,[])}),maps:get(Id,Reports,#{}))
        || #{id := Id}=Row <- Rows],
    Graph=graph_fields(GraphRead,Session,Present),
    Base=#{session => Session,device => Self,clock => maps:get(clock,Local),devices => Devices,
      recent_gossip => ba_gossip:recent_trace(),gossip_stats => ba_gossip:trace_stats(),
      state => maps:get(state,Session),observed_at_ms => erlang:system_time(millisecond)},
    maps:merge(Base,Graph).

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
        _ -> #{graph_scope => session,graph_stats => null}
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
