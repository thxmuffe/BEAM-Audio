%% Session observation: other Devices' capabilities through signed reads (ba_reads).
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
snapshot(#{metrics := Metrics,plain := Plain}) when is_boolean(Metrics),is_list(Plain),length(Plain)=<32 ->
    Local=ba_device_state:snapshot(),Session=maps:get(session,Local),Self=maps:get(device,Local),
    case Metrics andalso maps:get(state,Session)=:=authorized of
        true -> ba_audio_observer:request_levels();
        false -> ok
    end,
    %% An explicit observer reads the Devices it knows plus the ones Reception
    %% reports reachable; reading them is how it bumps into them.
    Peers=lists:usort([Self|maps:get(members,Session,[])++maps:get(participants,Session,[])]),Parent=self(),Ref=make_ref(),
    Workers=[{Peer,ba_session_scope:spawn_monitor(fun() -> Parent ! {Ref,Peer,read(Peer,Self,Metrics andalso not lists:member(Peer,Plain))} end)} || Peer <- Peers],
    ReadRows=collect(Workers,Ref,erlang:monotonic_time(millisecond)+6500,[]),
    Rows=case Metrics of
        true ->
            Levels=ba_audio_observer:session_levels(),
            Known=maps:from_list([{maps:get(id,Row),Row} || Row <- ReadRows]),
            Ids=lists:usort(maps:keys(Known)++maps:keys(Levels)),
            [meter_row(maps:get(Id,Known,#{id => Id,state => observed}),maps:get(Id,Levels,#{})) || Id <- Ids];
        false -> ReadRows
    end,
    #{session => Session,device => Self,clock => maps:get(clock,Local),devices => [named(Row,maps:get(names,maps:get(contacts,Local))) || Row <- Rows],
      state => maps:get(state,Session),observed_at_ms => erlang:system_time(millisecond)}.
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
read(Self,Self,Metrics) ->
    case ba_session_scope:whereis(ba_session_device_handler) of
        undefined ->
            %% An idle Device has no Session audio Handler. Report that honestly,
            %% so a local monitor can stay open across Create/Join/Leave.
            #{id => Self,local => true,state => idle,
              name => ba_device_label:local(Self)};
        _ -> #{id => Self,local => true,state => ok,capabilities => ba_session_device_handler:capabilities(Metrics)}
    end;
read(Peer,_,Metrics) ->
    try
        %% Each read authenticates itself; no prior connection is needed.
        fetch(Peer,Metrics)
    catch exit:_ -> #{id => Peer,state => unavailable} end.
fetch(Peer,Metrics) ->
    Result=read_capabilities(Peer,Metrics),
    case Result of
        {ok,C} -> #{id => Peer,state => ok,capabilities => C};
        {error,R} -> #{id => Peer,state => R}
    end.
collect([],_,_,Rows) -> lists:sort(fun(A,B) -> maps:get(id,A)<maps:get(id,B) end,Rows);
collect(Workers,Ref,Until,Rows) ->
    receive
        {Ref,Peer,Row} ->
            case lists:keytake(Peer,1,Workers) of
                {value,{_,{_,M}},Rest} -> demonitor(M,[flush]),collect(Rest,Ref,Until,[Row|Rows]);
                false -> collect(Workers,Ref,Until,Rows)
            end;
        {'DOWN',M,process,_,_} ->
            case [{P,W} || {P,{_,Mon}=W} <- Workers,Mon=:=M] of
                [{Peer,_}] -> collect(lists:keydelete(Peer,1,Workers),Ref,Until,[#{id => Peer,state => unavailable}|Rows]);
                _ -> collect(Workers,Ref,Until,Rows)
            end
    after max(0,Until-erlang:monotonic_time(millisecond)) ->
        [begin exit(P,kill),demonitor(M,[flush]) end || {_,{P,M}} <- Workers],
        collect([],Ref,Until,[#{id => Peer,state => timeout} || {Peer,_} <- Workers]++Rows)
    end.
read_capabilities(Peer,Metrics) -> ba_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => Metrics =/= false},6000).
