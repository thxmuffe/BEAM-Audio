%% Session observation: public Device capabilities via Quiescence gossip.
%% No audio subscription, hardware access or remote code execution.
-module(ba_monitor).
-export([snapshot/1,configure/2,recent_messages/1]).
configure(Device,Options) ->
    ok=ba_audio_diagnostics:validate_options(Options),
    #{device := Self}=ba_device_state:snapshot(),
    case Device of
        Self -> ba_audio_diagnostics:configure(Options);
        _ -> read_capabilities(Device,true)
    end.
snapshot(#{metrics := Metrics}=Options) when is_boolean(Metrics) ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    ShowLevels=Metrics orelse maps:get(<<"levels">>,Options,false)=:=true,
    case ShowLevels andalso maps:get(state,Session)=:=authorized of
        true -> ba_audio_observer:request_levels();
        false -> ok
    end,
    Limit=case maps:get(<<"peer_limit">>,Options,infinity) of
        Cap when is_integer(Cap),Cap>0 -> Cap;
        _ -> infinity
    end,
    ReadRows=case maps:get(state,Session) of
        authorized ->
            {ok,Replies}=ba_quiescence:collect(<<"monitor">>,maps:get(<<"die_off_ms">>,Options,2000),
                                              maps:get(<<"t_max_ms">>,Options,10000),reply_limit(Limit)),
            Heard=maps:from_list([{maps:get(id,Row),Row#{state => ok}} || Row <- Replies]),
            Known=lists:usort(maps:get(members,Session,[])++maps:get(participants,Session,[])),
            Peers=(lists:sort(maps:keys(Heard))--[Self])++[Id || Id <- Known,Id=/=Self,not is_map_key(Id,Heard)],
            [local_row(Self,Metrics)|[maps:get(Id,Heard,#{id => Id,state => timeout}) || Id <- take(Limit,Peers)]];
        _ -> [local_row(Self,Metrics)]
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
    Now=erlang:system_time(millisecond),
    Reports=ba_response_time:delay_reports(),
    Privileges=case maps:get(state,Session) of
        authorized -> ba_device_state:device_privileges();
        _ -> #{}
    end,
    Devices=[maps:merge(named(Row#{privileges => maps:get(Id,Privileges,[])}),maps:get(Id,Reports,#{}))
        || #{id := Id}=Row <- Rows],
    #{session => Session,device => Self,clock => maps:get(clock,Local),devices => Devices,
      recent_messages => recent_messages(maps:get(messages,Local,[])),
      graph_stats => graph_stats(Session),state => maps:get(state,Session),observed_at_ms => Now}.

recent_messages(Messages) ->
    %% Replay can deliver older chat after newer lines. Keep user-visible
    %% Session activity and chat in timestamp order.
    Ordered=lists:keysort(1,lists:filtermap(fun chat_text/1,Messages)),
    [Text || {_,Text} <- lists:nthtail(max(0,length(Ordered)-4),Ordered)].

chat_text(#{time := At,text := Text}=M) when not is_map_key(level,M) -> {true,{At,Text}};
chat_text(#{time := At,text := Text,level := info}) -> {true,{At,Text}};
chat_text(#{<<"time">> := At,<<"text">> := Text}=M) when not is_map_key(<<"level">>,M) -> {true,{At,Text}};
chat_text(#{<<"time">> := At,<<"text">> := Text,<<"level">> := <<"info">>}) -> {true,{At,Text}};
chat_text(_) -> false.

graph_stats(#{state := authorized}) ->
    try ba_connection_map:local() of
        {ok,#{stats := Stats}} -> Stats;
        _ -> null
    catch exit:_ -> null end;
graph_stats(_) -> null.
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
