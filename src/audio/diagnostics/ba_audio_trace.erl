%% Payload-free incident summaries. The engine's existing report drives deltas;
%% chat owns coalescing and signed Session distribution, never audio callbacks.
-module(ba_audio_trace).
-export([sample/2,emit/2,sink/1,wire/1,validate/1,text/1,summary/4,report/5]).

%% Where incidents go (measurements and Session chat) is set by the application
%% at start (ba_app), so this module, used from the lowest layers, calls nothing above it.
sink(Fun) when is_function(Fun,2) -> persistent_term:put({?MODULE,sink},Fun),ok.
emit(Reason,Fields) ->
    case persistent_term:get({?MODULE,sink},undefined) of
        undefined -> ok;
        Sink -> Sink(Reason,Fields)
    end.

sample(Audio,Previous) ->
    Rows=[{engine,#{ssrc => 0,incidents => maps:get(engine_incidents,Audio,#{})}}]++[{speaker,R} || R <- maps:get(speakers,Audio,[])]++[{capture,R} || R <- maps:get(captures,Audio,[])],
    Now=erlang:monotonic_time(millisecond),
    Next=lists:foldl(fun({Stage,Row},Acc0) ->
        Ssrc=maps:get(ssrc,Row),
        Acc=case Stage of
            capture ->
                Key0={capture,Ssrc,progress},Frames=maps:get(frames,Row,0),
                {OldFrames,At,Reported}=maps:get(Key0,Previous,{Frames,Now,false}),
                Stalled=Frames=:=OldFrames andalso Now-At>=2000,
                case {Stalled,Reported,Frames>OldFrames} of
                    {true,false,_} -> emit(<<"capture_no_progress">>,#{stage => <<"capture">>,ssrc => Ssrc,
                        confidence => <<"suspected">>,value => Now-At,description => <<"Capture has no new frames; the OS source may be idle.">>});
                    {_,true,true} -> emit(<<"capture_resumed">>,#{stage => <<"capture">>,ssrc => Ssrc,value => Now-At});
                    _ -> ok
                end,
                Acc0#{Key0 => {Frames,case Frames=:=OldFrames of true -> At;false -> Now end,Stalled}};
            _ -> Acc0
        end,
        maps:fold(fun(Reason,#{count := N}=Incident,A) ->
            Key={Stage,Ssrc,Reason},Old=maps:get(Key,Previous,0),Delta=case N>=Old of true -> N-Old;false -> N end,
            case Delta>0 of
                true -> emit(atom_to_binary(Reason),
                    (maps:with([host_ns,session_us,position,value],Incident))#{stage => atom_to_binary(Stage),
                        ssrc => Ssrc,count => Delta,rate => maps:get(rate,Row,0),response_ms => maps:get(delay_ms,Row,0)});
                false -> ok
            end,
            A#{Key => N}
        end,Acc,maps:get(incidents,Row,#{}))
    end,#{},Rows),
    Next.

wire(Fields) ->
    Keys=[reason,stage,count,session_us,host_ns,position,value,ssrc,rate,response_ms,confidence,first_us,description],
    Defaults=#{stage => <<"device">>,count => 1,confidence => <<"observed">>,session_us => erlang:system_time(microsecond)},
    W=maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(maps:merge(Defaults,maps:with(Keys,Fields)))]),
    ok=validate(W),W.
validate(W) when is_map(W),map_size(W)=<13 ->
    true=lists:all(fun(K) -> lists:member(K,[<<"reason">>,<<"stage">>,<<"count">>,<<"session_us">>,<<"host_ns">>,
        <<"position">>,<<"value">>,<<"ssrc">>,<<"rate">>,<<"response_ms">>,<<"confidence">>,<<"first_us">>,<<"description">>]) end,maps:keys(W)),
    [begin V=maps:get(K,W),true=is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<64 end || K <- [<<"reason">>,<<"stage">>]],
    true=lists:member(maps:get(<<"confidence">>,W),[<<"observed">>,<<"suspected">>]),
    true=is_integer(maps:get(<<"count">>,W)) andalso maps:get(<<"count">>,W)>0,
    maps:foreach(fun(K,V) -> case K of
        <<"description">> -> true=is_binary(V) andalso byte_size(V)=<200;
        _ -> case lists:member(K,[<<"reason">>,<<"stage">>,<<"confidence">>]) of
            true -> ok;false -> true=((is_integer(V) andalso abs(V)=<9223372036854775807) orelse V=:=null) end
        end end,W),
    true=iolist_size(json:encode(W))=<450,ok.
%% One bounded Device report per interval. Detailed incidents stay in native
%% counters and the opt-in measurement recorder, rather than individual chats.
%% Send faults once on entry, and report new incidents even during an
%% existing fault. Successful state changes and feed progress stay local.
report(Window,Events,Audio,Overflow,Previous) ->
    Errors=[K || K <- [speaker,broadcast,microphone],
                 #{state := error} <- [maps:get(K,Audio,#{})]],
    Drops=maps:get(dropped_buffers,maps:get(measure,Audio,#{}),0),
    {OldErrors,OldDrops}=Previous,
    New=[wire(#{reason => <<(atom_to_binary(K))/binary,"_error">>}) || K <- Errors--OldErrors],
    Lost=[wire(#{reason => <<"feed_drops">>,count => Drops-OldDrops}) || Drops>OldDrops],
    Problems=New++Lost++[E || #{<<"reason">> := R}=E <- Events,problem(R)],
    Result=case Problems=:=[] andalso Overflow=:=0 of
        true -> none;
        false ->
            Recovery=[E || #{<<"reason">> := R}=E <- Events,
                          R=:= <<"recovery_requested">> orelse R=:= <<"recovery_received">>],
            summary(Window,Problems++Recovery,Audio,Overflow)
    end,
    {Result,{Errors,Drops}}.

%% New failure reasons default to visible. Preserve all events in measurements.
problem(Reason) ->
    not lists:member(Reason,[
        <<"initial_clock_mapping">>,<<"clock_slew">>,<<"response_time_changed">>,
        <<"capture_started">>,<<"capture_resumed">>,<<"engine_report_resumed">>,
        <<"hardware_route_changed">>,<<"hardware_interruption_ended">>,
        <<"stream_stop_requested">>,<<"output_hold_changed">>,<<"engine_host_changed">>,
        <<"audio_lifecycle_changed">>,<<"primary_changed">>,
        <<"recovery_requested">>,<<"recovery_received">>]).

summary(WindowMs,Events,Audio,Overflow) ->
    Counts=lists:foldl(fun(W,A) ->
        R=maps:get(<<"reason">>,W),N=maps:get(<<"count">>,W),
        maps:update_with(R,fun(Old) -> Old+N end,N,A)
    end,#{},Events),
    Common=[<<"packet_gap">>,<<"recovery_requested">>,<<"recovery_received">>,<<"missing_frames">>,<<"late_packet">>],
    Other=maps:without(Common,Counts),
    Details=[io_lib:format("~ts=~b",[binary:replace(R,<<"_">>,<<" ">>,[global]),N]) ||
        {R,N} <- lists:sublist(lists:sort(maps:to_list(Other)),3)],
    State=fun(Key) -> maps:get(state,maps:get(Key,Audio,#{}),unavailable) end,
    Main=io_lib:format("Audio: capture ~s, playback ~s. Last ~b s.",[State(broadcast),State(speaker),max(1,WindowMs div 1000)]),
    Packets=case maps:with(Common,Counts) of
        Empty when map_size(Empty)=:=0 -> [];
        _ -> io_lib:format(" Gaps ~b, requests ~b, recovered ~b, missing ~b frames, late ~b.",
                           [maps:get(R,Counts,0) || R <- Common])
    end,
    Extra=case Details of [] -> [];_ -> [" Other: ",lists:join(", ",Details),"."] end,
    %% Native capture feed (cumulative since the engine started): tells silence
    %% from missing buffers. "n/a": the engine reported no feed counters.
    Feed=case maps:get(measure,Audio,#{}) of
        #{audio_app := #{buffers := B},audio_mic := #{buffers := Mic},video := #{buffers := V},
          samples := N,non_zero_samples := Z,dropped_buffers := Drops} ->
            io_lib:format(" Feed: app ~b buf, ~b/~b non-zero, drops ~b; mic ~b, video ~b.",[B,Z,N,Drops,Mic,V]);
        _ -> " Feed: n/a."
    end,
    Dropped=case Overflow of 0 -> [];_ -> io_lib:format(" Unqueued: ~b.",[Overflow]) end,
    Description=unicode:characters_to_binary([Main,Extra,Packets,Dropped,Feed]),
    %% All generated names/counters are ASCII; wire descriptions have a 200 B cap.
    Bounded=case byte_size(Description)>200 of true -> <<(binary:part(Description,0,197))/binary,"...">>;false -> Description end,
    wire(#{reason => <<"audio_status">>,stage => <<"device">>,description => Bounded,count => 1}).

text(#{<<"reason">> := <<"audio_status">>,<<"description">> := Description}) -> Description;
text(W) ->
    Reason=maps:get(<<"reason">>,W),N=maps:get(<<"count">>,W),Rate=maps:get(<<"rate">>,W,0),
    Duration=case Reason=:=<<"missing_frames">> andalso Rate>0 of
        true -> io_lib:format(" (~.1f ms of audio)",[N*1000/Rate]);false -> [] end,
    At=case maps:get(<<"session_us">>,W,null) of null -> "unknown";T -> calendar:system_time_to_rfc3339(T,[{unit,microsecond},{offset,"Z"}]) end,
    Main=iolist_to_binary(io_lib:format("Trace [~s]: ~s; ~s, count ~p~s; ~s, position ~p, detail ~p.",
        [maps:get(<<"stage">>,W),binary:replace(Reason,<<"_">>,<<" ">>,[global]),maps:get(<<"confidence">>,W),N,Duration,
         At,maps:get(<<"position">>,W,-1),maps:get(<<"value">>,W,0)])),
    case maps:get(<<"description">>,W,<<>>) of <<>> -> Main;D -> <<Main/binary," ",D/binary>> end.
