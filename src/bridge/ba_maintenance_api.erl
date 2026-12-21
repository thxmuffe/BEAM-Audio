%% Maintenance: owner-local measurement and test commands, for the CLI and
%% system tests: recording this Device's speaker, playing and analysing synth
%% signals, one local calibration round, the output correction, native stream
%% statistics and fault injection. Never client methods: apps and web pages cannot send
%% them. ba_device_api hands these methods here.
-module(ba_maintenance_api).
-export([methods/0,command/1]).

methods() ->
    [<<"record_speaker">>,<<"record_speaker_stop">>,<<"calibrate_local">>,<<"synth_tones">>,<<"synth_sweep">>,<<"analyse_tones">>,<<"analyse_sweep">>,<<"analysis_result">>,<<"output_correction">>,<<"audio_streams">>,<<"audio_devices">>,<<"test_clock_shift">>,<<"interrupt_audio">>].

%% Tests: write this Device's speaker mix to a float WAV (and Path.json when stopped).
%% Owner-local only: not a client method, so apps and web pages cannot send it.
command(#{<<"method">> := <<"record_speaker">>,<<"path">> := Path}) when is_binary(Path) ->
    case filename:pathtype(Path) of
        absolute -> record(#{op => record_start,path => Path});
        _ -> {error,<<"Use an absolute path.">>}
    end;
command(#{<<"method">> := <<"record_speaker_stop">>}) -> record(#{op => record_stop});
%% One local round. Retrieve the channel pairs through analysis_result.
command(#{<<"method">> := <<"calibrate_local">>}) -> ba_local_calibration:start();
%% A random sequence (ms long, default 4 s) from the broadcast's synth, starting
%% at Session time session_ns, or 500 ms from now. Replies the start and the tones.
command(#{<<"method">> := <<"synth_tones">>}=R) ->
    Tones=ba_synth:random_tones(case R of #{<<"ms">> := Total} when is_integer(Total),Total>=100,Total=<60000 -> Total;_ -> 4000 end),
    case ba_audio_capture:synth_play(broadcast,synth_start(R),{tones,Tones}) of
        {ok,At} -> {ok,#{session_ns => At,tones => [#{hz => Hz,ms => Ms} || {Hz,Ms} <- Tones]}};
        Error -> Error
    end;
%% Calibration's output correction (ms, may be fractional): this Device's speaker
%% plays that much later (negative: earlier) than its platform says. Without ms it reads it.
command(#{<<"method">> := <<"output_correction">>,<<"ms">> := Ms}) ->
    case ba_audio_engine:set_output_correction(Ms) of ok -> {ok,#{ms => Ms}};Error -> Error end;
command(#{<<"method">> := <<"output_correction">>}) -> {ok,#{ms => ba_audio_engine:output_correction_ms()}};
%% An exponential sine sweep (f1 to f2 Hz, default 20-20000, over ms, default
%% 4 s) from the broadcast's synth, starting at Session time session_ns, or
%% 500 ms from now. Replies the start and the sweep.
command(#{<<"method">> := <<"synth_sweep">>}=R) ->
    case sweep(R) of
        {ok,{sweep,F1,F2,Ms}=Sweep} ->
            case ba_audio_capture:synth_play(broadcast,synth_start(R),Sweep) of
                {ok,At} -> {ok,#{session_ns => At,f1 => F1,f2 => F2,ms => Ms}};
                Error -> Error
            end;
        Error -> Error
    end;
%% Starts finding the synth's sequence (as synth_tones replied) in a
%% record_speaker recording; replies at once with the analysis id.
command(#{<<"method">> := <<"analyse_tones">>,<<"path">> := Path,<<"tones">> := Tones,<<"session_ns">> := Start})
  when is_binary(Path),is_list(Tones),is_integer(Start) ->
    analyse(Path,{tones,[{Hz,Ms} || #{<<"hz">> := Hz,<<"ms">> := Ms} <- Tones]},Start);
%% The same for a sweep (f1, f2, ms as synth_sweep replied): its impulse response.
command(#{<<"method">> := <<"analyse_sweep">>,<<"path">> := Path,<<"session_ns">> := Start}=R)
  when is_binary(Path),is_integer(Start) ->
    case sweep(R) of {ok,Sweep} -> analyse(Path,Sweep,Start);Error -> Error end;
%% Waits for an analysis to finish (timeout_ms, default 30 s) and replies its result.
command(#{<<"method">> := <<"analysis_result">>,<<"id">> := Id}=R) when is_binary(Id) ->
    ba_analysis:result(Id,maps:get(<<"timeout_ms">>,R,30000));
%% Bounded native measurements through the same owner-local CLI API.
command(#{<<"method">> := <<"audio_streams">>}) ->
    case record(#{op => stream_stats}) of
        {ok,#{speakers := Rows}=Stats} ->
            Connections=ba_stream_host:published_connections(),
            Peers=maps:from_list([{Conn,Peer} || #{role := receiver,conn := Conn,peer := Peer} <- Connections]),
            View=ba_stream_host:published_snapshot(),
            Paths=maps:get(input_paths,View,[]),
            {ok,Stats#{route_decisions => maps:get(route_decisions,View,#{}),
                        speakers := [R#{source_peer => maps:get(maps:get(source_conn,R,null),Peers,null),
                inputs => [P || #{ssrc := I}=P <- Paths,I=:=maps:get(ssrc,R)]} || R <- Rows]}};
        Error -> Error
    end;
command(#{<<"method">> := <<"audio_devices">>}) -> record(#{op => audio_devices});
%% Owner-local fault injection, timed entirely in native code. Signalling,
%% clocks, other Devices and the backup connections keep running.
%% Test fault injection (owner-local; the engine refuses it unless started with
%% BA_ENGINE_TEST_HOOKS): move the engine's clock map by `ms`, then read UTC again.
command(#{<<"method">> := <<"test_clock_shift">>,<<"ms">> := Ms}) when is_integer(Ms) ->
    case record(#{op => test_clock_shift,ns => Ms*1000000}) of
        {ok,_} -> ba_clock:resync(explicit),ok;
        Error -> Error
    end;
command(#{<<"method">> := <<"interrupt_audio">>,<<"ssrc">> := Ssrc,<<"duration_ms">> := Ms}=R)
        when is_integer(Ssrc),Ssrc>=0,Ssrc=<16#ffffffff,is_integer(Ms),Ms>=1,Ms=<5000 ->
    interrupt_audio(R,Ssrc,Ms).

synth_start(#{<<"session_ns">> := N}) when is_integer(N) -> {session_ns,N};
synth_start(_) -> {in_ms,500}.
sweep(R) ->
    F1=maps:get(<<"f1">>,R,20),F2=maps:get(<<"f2">>,R,20000),Ms=maps:get(<<"ms">>,R,4000),
    case lists:all(fun is_integer/1,[F1,F2,Ms]) andalso F1>0 andalso F2>F1 andalso F2=<24000 andalso Ms>0 andalso Ms=<60000 of
        true -> {ok,{sweep,F1,F2,Ms}};
        false -> {error,<<"A sweep needs whole numbers 0 < f1 < f2 =< 24000 Hz and 0 < ms =< 60000.">>}
    end.
analyse(Path,Signal,Start) ->
    case ba_analysis:start(binary_to_list(Path),Signal,Start) of
        {ok,Id} -> {ok,#{id => Id}};
        Error -> Error
    end.

record(Command) ->
    {ok,Engine}=ba_audio_engine:ensure(),
    ba_audio_engine:command(Engine,Command).

interrupt_audio(R,Ssrc,Ms) ->
    Command=#{op => interrupt_audio,ssrc => Ssrc,duration_ms => Ms},
    Selected=case maps:find(<<"provider">>,R) of
        error -> {ok,Command};
        {ok,Provider} ->
            case lists:usort([C || #{role := receiver,peer := P,ssrc := I,conn := C} <-
                    ba_stream_host:published_connections(),P=:=Provider,I=:=Ssrc]) of
                [Conn|_] -> {ok,Command#{conn => Conn}};
                [] -> {error,<<"No stream from that provider is connected.">>}
            end
    end,
    Result=case Selected of {ok,C} -> record(C);Error -> Error end,
    case {Result,maps:get(<<"wait">>,R,false)} of
        {{ok,#{start_ns := Start}},true} ->
            %% Wait in this API job, never in the native engine/audio threads.
            timer:sleep(Ms),
            {ok,#{speakers := Rows}}=record(#{op => stream_stats}),
            case [Fault || #{ssrc := I,interruption := #{start_ns := At}=Fault} <- Rows,I=:=Ssrc,At=:=Start] of
                [Fault] -> {ok,Fault};
                _ -> {error,<<"The stream changed during the interruption.">>}
            end;
        _ -> Result
    end.

