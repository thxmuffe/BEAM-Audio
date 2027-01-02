%% Maintenance: owner-local measurement and test commands, for the CLI and
%% system tests: recording this Device's speaker, playing and analysing synth
%% signals, one local calibration round, the output correction, native stream
%% statistics and fault injection. The CLI only: apps and web pages cannot
%% send them. The Device API dispatches them through the configured provider list.
-module(ba_maintenance_api).
-behaviour(device_api).
-export([commands/0,command/2]).

-spec commands() -> [device_api:command()].
commands() -> [
    {record_speaker,owner,action,<<"Write this Device's speaker mix to a float WAV (and Path.json when stopped).">>,
        [{<<"path">>,<<"string">>,required,<<"An absolute path.">>}]},
    {record_speaker_stop,owner,action,<<"Stop recording the speaker mix.">>,[]},
    {calibrate_local,owner,action,<<"One local calibration round; its channel pairs through analysis_result.">>,[]},
    {calibrate_output,owner,action,<<"Set the delay of the separate speaker playing now by comparing it with the built-in ones (macOS). The result is said in Chat.">>,[]},
    {synth_tones,owner,action,<<"A random tone sequence from the broadcast's synth; replies its start and tones.">>,
        [{<<"ms">>,<<"integer">>,optional,<<"Length, 100 to 60000; 4000 by default.">>},
         {<<"session_ns">>,<<"integer">>,optional,<<"Session time to start at; 500 ms from now by default.">>}]},
    {synth_sweep,owner,action,<<"An exponential sine sweep from the broadcast's synth; replies its start.">>,
        [{<<"f1">>,<<"integer">>,optional,<<"From, Hz; 20 by default.">>},{<<"f2">>,<<"integer">>,optional,<<"To, Hz; 20000 by default.">>},
         {<<"ms">>,<<"integer">>,optional,<<"Length; 4000 by default.">>},
         {<<"session_ns">>,<<"integer">>,optional,<<"Session time to start at; 500 ms from now by default.">>}]},
    {analyse_tones,owner,action,<<"Start finding synth_tones' sequence in a recording; replies the analysis id.">>,
        [{<<"path">>,<<"string">>,required,<<"The recording.">>},{<<"tones">>,<<"array">>,required,<<"As synth_tones replied.">>},
         {<<"session_ns">>,<<"integer">>,required,<<"Its start, as synth_tones replied.">>}]},
    {analyse_sweep,owner,action,<<"Start measuring a sweep's impulse response in a recording; replies the analysis id.">>,
        [{<<"path">>,<<"string">>,required,<<"The recording.">>},{<<"session_ns">>,<<"integer">>,required,<<"Its start.">>},
         {<<"f1">>,<<"integer">>,optional,<<"As synth_sweep replied.">>},{<<"f2">>,<<"integer">>,optional,<<"As synth_sweep replied.">>},
         {<<"ms">>,<<"integer">>,optional,<<"As synth_sweep replied.">>}]},
    {analysis_result,owner,read,<<"Wait for an analysis to finish and reply its result.">>,
        [{<<"id">>,<<"string">>,required,<<"The analysis id.">>},{<<"timeout_ms">>,<<"integer">>,optional,<<"30000 by default.">>}]},
    {output_correction,owner,action,<<"Read, or with ms set, how much later than its platform says this Device's speaker plays.">>,
        [{<<"ms">>,<<"number">>,optional,<<"The correction; negative is earlier.">>}]},
    {audio_streams,owner,read,<<"The native engine's stream statistics, with route decisions.">>,[]},
    {audio_devices,owner,read,<<"The audio devices the engine sees.">>,[]},
    {test_clock_shift,owner,action,<<"Test hook: move the engine's clock map by ms, then read UTC again.">>,
        [{<<"ms">>,<<"integer">>,required,<<"How far.">>}]},
    {interrupt_audio,owner,action,<<"Test hook: interrupt one incoming stream in native code.">>,
        [{<<"ssrc">>,<<"integer">>,required,<<"The stream.">>},{<<"duration_ms">>,<<"integer">>,required,<<"1 to 5000.">>},
         {<<"provider">>,<<"string">>,optional,<<"Only the connection from this Device.">>},
         {<<"wait">>,<<"boolean">>,optional,<<"Reply once the interruption is over, with its result.">>}]}].

command(record_speaker,#{<<"path">> := Path}) when is_binary(Path) ->
    case filename:pathtype(Path) of
        absolute -> record(#{op => record_start,path => Path});
        _ -> {error,<<"Use an absolute path.">>}
    end;
command(record_speaker_stop,_) -> record(#{op => record_stop});
%% One local round. Retrieve the channel pairs through analysis_result.
command(calibrate_local,_) -> ba_local_calibration:start();
%% What an uncalibrated output does by itself, on demand.
command(calibrate_output,_) ->
    ba_local_calibration:compare(maps:get(outputs,ba_session_alignment:settings()));
%% A random sequence (ms long, default 4 s) from the broadcast's synth, starting
%% at Session time session_ns, or 500 ms from now. Replies the start and the tones.
command(synth_tones,R) ->
    Tones=ba_synth:random_tones(case R of #{<<"ms">> := Total} when is_integer(Total),Total>=100,Total=<60000 -> Total;_ -> 4000 end),
    case ba_audio_capture:synth_play(broadcast,synth_start(R),{tones,Tones}) of
        {ok,At} -> {ok,#{session_ns => At,tones => [#{hz => Hz,ms => Ms} || {Hz,Ms} <- Tones]}};
        Error -> Error
    end;
%% Calibration's output correction (ms, may be fractional): this Device's speaker
%% plays that much later (negative: earlier) than its platform says. Without ms it reads it.
command(output_correction,#{<<"ms">> := Ms}) ->
    case ba_audio_engine:set_output_correction(Ms) of ok -> {ok,#{ms => Ms}};Error -> Error end;
command(output_correction,_) -> {ok,#{ms => ba_audio_engine:output_correction_ms()}};
%% An exponential sine sweep (f1 to f2 Hz, default 20-20000, over ms, default
%% 4 s) from the broadcast's synth, starting at Session time session_ns, or
%% 500 ms from now. Replies the start and the sweep.
command(synth_sweep,R) ->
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
command(analyse_tones,#{<<"path">> := Path,<<"tones">> := Tones,<<"session_ns">> := Start})
  when is_binary(Path),is_list(Tones),is_integer(Start) ->
    analyse(Path,{tones,[{Hz,Ms} || #{<<"hz">> := Hz,<<"ms">> := Ms} <- Tones]},Start);
%% The same for a sweep (f1, f2, ms as synth_sweep replied): its impulse response.
command(analyse_sweep,#{<<"path">> := Path,<<"session_ns">> := Start}=R)
  when is_binary(Path),is_integer(Start) ->
    case sweep(R) of {ok,Sweep} -> analyse(Path,Sweep,Start);Error -> Error end;
%% Waits for an analysis to finish (timeout_ms, default 30 s) and replies its result.
command(analysis_result,#{<<"id">> := Id}=R) when is_binary(Id) ->
    ba_analysis:result(Id,maps:get(<<"timeout_ms">>,R,30000));
%% Bounded native measurements through the same owner-local CLI API.
command(audio_streams,_) ->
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
command(audio_devices,_) -> record(#{op => audio_devices});
%% Owner-local fault injection, timed entirely in native code. Signalling,
%% clocks, other Devices and the backup connections keep running.
%% Test fault injection (owner-local; the engine refuses it unless started with
%% BA_ENGINE_TEST_HOOKS): move the engine's clock map by `ms`, then read UTC again.
command(test_clock_shift,#{<<"ms">> := Ms}) when is_integer(Ms) ->
    case record(#{op => test_clock_shift,ns => Ms*1000000}) of
        {ok,_} -> swarm_clock:resync(explicit),ok;
        Error -> Error
    end;
command(interrupt_audio,#{<<"ssrc">> := Ssrc,<<"duration_ms">> := Ms}=R)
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

