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
snapshot(#{metrics := Metrics}=Options) when is_boolean(Metrics) ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    ShowLevels=Metrics orelse maps:get(<<"levels">>,Options,false)=:=true,
    case ShowLevels andalso maps:get(state,Session)=:=authorized of
        true -> ba_audio_observer:request_levels();
        false -> ok
    end,
    ReadRows=case maps:get(state,Session) of
        authorized ->
            {ok,Replies}=ba_quiescence:collect(<<"monitor">>,maps:get(<<"die_off_ms">>,Options,2000),
                                              maps:get(<<"t_max_ms">>,Options,10000)),
            Heard=maps:from_list([{maps:get(id,Row),Row#{state => ok}} || Row <- Replies]),
            Ids=lists:usort([Self|maps:keys(Heard)++maps:get(members,Session,[])++maps:get(participants,Session,[])]),
            [case Id=:=Self of
                true -> local_row(Self,Metrics);
                false -> maps:get(Id,Heard,#{id => Id,state => timeout})
            end || Id <- Ids];
        _ -> [local_row(Self,Metrics)]
    end,
    Rows=case ShowLevels of
        true ->
            Levels=ba_audio_observer:session_levels(),
            Known=maps:from_list([{maps:get(id,Row),Row} || Row <- ReadRows]),
            MeterIds=lists:usort(maps:keys(Known)++maps:keys(Levels)),
            [meter_row(maps:get(Id,Known,#{id => Id,state => observed}),maps:get(Id,Levels,#{})) || Id <- MeterIds];
        false -> ReadRows
    end,
    Names=maps:get(names,maps:get(contacts,Local)),
    Now=erlang:system_time(millisecond),
    Reports=maps:from_list([{Id,#{reported_delay_ms => round(Sum/(Count*1000000)),
                                reported_delay_age_ms => max(0,Now-Revision)}}
        || #{author := Id,revision := Revision,value := #{<<"count">> := Count,<<"sum_ns">> := Sum}}
            <- ba_gossip:records(<<"response">>),Count>0]),
    Privileges=case maps:get(state,Session) of
        authorized -> ba_device_state:device_privileges();
        _ -> #{}
    end,
    Devices=[maps:merge(named(Row#{privileges => maps:get(Id,Privileges,[])},Names),maps:get(Id,Reports,#{}))
        || #{id := Id}=Row <- Rows],
    #{session => Session,device => Self,clock => maps:get(clock,Local),devices => Devices,
      state => maps:get(state,Session),observed_at_ms => Now}.
meter_row(Row,Levels) when map_size(Levels)=:=0 -> Row;
meter_row(Row,Levels) ->
    Caps=maps:get(capabilities,Row,#{}),Audio=maps:get(<<"audio">>,Caps,#{}),
    Updated=maps:fold(fun(Key,Level,Acc) ->
        Entry=maps:get(Key,Acc,#{<<"state">> => <<"observed">>}),
        Stage=case Key of <<"speaker">> -> <<"output_submitted">>;_ -> <<"capture">> end,
        Acc#{Key => maps:merge(Entry,Level#{<<"meter_stage">> => Stage})}
    end,Audio,Levels),
    Row#{capabilities => Caps#{<<"audio">> => Updated}}.

named(#{id := Id}=Row,Names) ->
    Caps=maps:get(capabilities,Row,#{}),
    case maps:get(<<"device_name">>,Caps,maps:get(Id,Names,<<>>)) of
        <<>> -> Row;Name -> Row#{name => Name}
    end.
local_row(Self,Metrics) ->
    case ba_session_scope:whereis(ba_session_device_handler) of
        undefined -> #{id => Self,local => true,state => idle,name => ba_device_label:local(Self)};
        _ -> #{id => Self,local => true,state => ok,capabilities => ba_session_device_handler:capabilities(Metrics)}
    end.
read_capabilities(Peer,Metrics) -> ba_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => Metrics =/= false},6000).
