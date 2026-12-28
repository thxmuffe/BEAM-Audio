%% Audio's incidents: what the engine's report says changed (sample/2), and
%% the periodic audio summary that Session chat sends (report/4, registered
%% with swarm_trace by ba_app). The records themselves are swarm_trace's.
-module(ba_audio_trace).
-export([sample/2,report/4,engine_stall/1]).
-ifdef(TEST).
-export([report/5,summary/4]).
-endif.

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
                    {true,false,_} -> swarm_trace:emit(<<"capture_no_progress">>,#{stage => <<"capture">>,ssrc => Ssrc,
                        confidence => <<"suspected">>,value => Now-At,description => <<"Capture has no new frames; the OS source may be idle.">>});
                    {_,true,true} -> swarm_trace:emit(<<"capture_resumed">>,#{stage => <<"capture">>,ssrc => Ssrc,value => Now-At});
                    _ -> ok
                end,
                Acc0#{Key0 => {Frames,case Frames=:=OldFrames of true -> At;false -> Now end,Stalled}};
            _ -> Acc0
        end,
        maps:fold(fun(Reason,#{count := N}=Incident,A) ->
            Key={Stage,Ssrc,Reason},Old=maps:get(Key,Previous,0),Delta=case N>=Old of true -> N-Old;false -> N end,
            case Delta>0 of
                true -> swarm_trace:emit(atom_to_binary(Reason),
                    (maps:with([host_ns,session_us,position,value],Incident))#{stage => atom_to_binary(Stage),
                        ssrc => Ssrc,count => Delta,rate => maps:get(rate,Row,0),response_ms => maps:get(delay_ms,Row,0)});
                false -> ok
            end,
            A#{Key => N}
        end,Acc,maps:get(incidents,Row,#{}))
    end,#{},Rows),
    Next.

%% The summary for the last window, from this Device's audio state.
report(Window,Events,Overflow,Previous) ->
    Audio=swarm_published_state:get(ba_audio_handler_state,[audio],#{}),
    Feed=case swarm_published_state:read(ba_audio_connection_stats) of
        {ok,#{value := #{audio := #{measure := M}}}} -> #{measure => M};
        _ -> #{}
    end,
    report(Window,Events,maps:merge(Audio,Feed),Overflow,Previous).

%% One bounded Device report per interval. Detailed incidents stay in native
%% counters and the opt-in measurement recorder, rather than individual chats.
%% Send faults once on entry, and report new incidents even during an
%% existing fault. Successful state changes and feed progress stay local.
report(Window,Events,Audio,Overflow,Previous) ->
    Errors=[K || K <- [speaker,broadcast,microphone],
                 #{state := error} <- [maps:get(K,Audio,#{})]],
    Drops=maps:get(dropped_buffers,maps:get(measure,Audio,#{}),0),
    {OldErrors,OldDrops}=Previous,
    New=[swarm_trace:wire(#{reason => <<(atom_to_binary(K))/binary,"_error">>}) || K <- Errors--OldErrors],
    Lost=[swarm_trace:wire(#{reason => <<"feed_drops">>,count => Drops-OldDrops}) || Drops>OldDrops],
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
    swarm_trace:wire(#{reason => <<"audio_status">>,stage => <<"device">>,description => Bounded,count => 1}).


-define(CALLBACK_MS,60).  % speaker callbacks are normally 5-25 ms apart
-define(PACKET_MS,100).

%% The engine's per-second counters (ba_audio_engine): report what exceeds a limit.
engine_stall(#{render_gap_ms := Render,packet_gap_ms := Packet,report_wait_ms := Wait}) ->
    case [{T,Ms} || {T,Ms,Limit} <- [{"speaker callbacks",Render,?CALLBACK_MS},{"packet thread",Packet,?PACKET_MS},
                                     {"engine report",Wait,?PACKET_MS}],Ms>=Limit] of
        [] -> ok;
        Late -> note(["Audio engine waited: ",lists:join(", ",[io_lib:format("~s ~p ms",[T,Ms]) || {T,Ms} <- Late]),"."])
    end;
engine_stall(_) -> ok.

%% Engine diagnostics still carry information absent from the graph.
note(Text) ->
    Line=iolist_to_binary(["System: ",Text]),
    logger:warning("~s",[Line]),
    [Chat ! {swarm_debug_notice,Line} || Chat <- swarm_session_scope:all(swarm_chat)],
    ok.
