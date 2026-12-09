#!/usr/bin/env escript
%%! -noshell
%% Audio engine measurement (macOS, Windows): one sender capturing a test tone and two
%% receivers rendering through null output (--audible selects hardware), over ICE connections
%% (libjuice, local candidates) with SRTP and FLAC, all on one Session clock
%% (this host's Erlang clock).
%%
%% Reports each engine's own scheduling error: how far the device position is
%% from where the Session timeline says it should be, using render timestamps
%% (OS callback timestamps and device latency with --audible). This is software
%% scheduling evidence, not physical speaker timing.
%%
%% Usage: escript tests/macOS/audio-engine-sync.escript [--audible] [--seconds N] [--source system] [--loss PERCENT] [--skew-ms N] [--delay-ms N]
%% --routing runs one sender and one receiver over two ICE paths and tests
%% Erlang's route choice against the engine's real duplicate reports.
%% --skew-ms sets receiver 2's Session clock N ms ahead of the others. Its
%% clock probe must measure that and place the stream on its own clock, so it
%% plays as receiver 1 does after one re-position, and measures the same need.
%% --loss drops that share of the sender's first transmissions; receivers must
%% recover them by asking again (NACK) within the 200 ms delay.
%% --source system sends this Mac's own output (System Audio Recording
%% permission) instead of the tone; with --audible you hear it twice more,
%% 200 ms later, through both receivers.
-mode(compile).

main(Args) ->
    Root=filename:absname(filename:join([filename:dirname(escript:script_name()),"..",".."])),
    [code:add_patha(P) || P <- filelib:wildcard(filename:join(Root,"builds/intermediates/control/default/lib/*/ebin"))],
    Engine=ba_audio_engine:program(filename:join(Root,"builds")),
    case filelib:is_regular(Engine) of
        true -> ok;
        false -> io:format("UNAVAILABLE: build the engine (scripts/platforms/macOS/build-engine.sh, Windows: build-engine.py)~n"),halt(2)
    end,
    logger:set_primary_config(level,warning),
    process_flag(trap_exit,true),
    case Args of
        ["--null-output-check"] -> null_output_check(Engine);
        ["--recording"] -> recording_check(Engine);
        ["--routing"] -> routing(Engine);
        ["--forwarding"] -> forwarding(Engine);
        _ -> measure(Args,Engine)
    end.

measure(Args,Engine) ->
    %% Normal rendering and level analysis continue in the null sink.
    Output=case lists:member("--audible",Args) of true -> device;false -> null end,
    Gain=0.1,
    Seconds=option("--seconds",Args,20),
    Source=list_to_binary(option("--source",Args,"tone")),
    Loss=option("--loss",Args,0),
    Skew=option("--skew-ms",Args,0),
    %% Every engine maps its host clock to this Erlang node's system time;
    %% receiver 2 reads it Skew ms ahead.
    [Sender,R1,R2]=[start(Engine,A,Output) || A <- [0,0,Skew]],
    Key=crypto:strong_rand_bytes(30),Ssrc=rand:uniform(16#7fffffff),Delay=option("--delay-ms",Args,200),
    %% The stream keeps the capture device's rate; each receiver resamples once.
    {ok,#{input_rate := Rate}}=ba_audio_engine:command(Sender,#{op => start_capture,source => Source,ssrc => Ssrc,key => Key}),
    Conns=[link(Sender,R,N) || {R,N} <- [{R1,1},{R2,2}]],
    {ok,_}=ba_audio_engine:command(Sender,#{op => route,ssrc => Ssrc,conns => Conns}),
    {ok,_}=ba_audio_engine:command(Sender,#{op => test_loss,percent => Loss}),
    receive {ba_audio_engine,Sender,#{event := <<"capture_started">>}} -> ok
    after 3000 -> io:format("FAIL: capture never started~n"),halt(1) end,
    {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Sender,#{op => capture_index,ssrc => Ssrc}),
    OutRates=[begin {ok,#{output_rate := O}}=ba_audio_engine:command(R,#{op => start_speaker,ssrc => Ssrc,rate => Rate,
        position => Position,delay_ms => Delay,key => Key,gain => Gain,packet_index => Index}),O end || R <- [R1,R2]],
    io:format("~ts ~p Hz capture and stream -> outputs ~p Hz; delay ~p ms; ~p s; ~s~n",
        [Source,Rate,OutRates,Delay,Seconds,case Output of device -> "audible";null -> "null output" end]),
    io:format("~6s  ~-24s ~-36s ~-36s~n",["t s","sender error us (mean/max)","receiver 1 error us / missing late","receiver 2 error us / missing late"]),
    %% The first window includes start-up positioning; judge the rest.
    timer:sleep(Delay+2000),[ba_audio_engine:command(E,#{op => status}) || E <- [Sender,R1,R2]],
    %% A skewed receiver re-positions once, early; judge what follows.
    Warm=[begin {ok,S}=ba_audio_engine:command(R,#{op => status}),hd(maps:get(speakers,S)) end || R <- [R1,R2]],
    [ba_audio_engine:command(R,#{op => response}) || R <- [R1,R2]],
    Rows=[sample(T,Sender,R1,R2) || T <- lists:seq(2,Seconds,2)],
    Final=[begin {ok,S}=ba_audio_engine:command(R,#{op => status}),hd(maps:get(speakers,S)) end || R <- [R1,R2]],
    {ok,SenderFinal}=ba_audio_engine:command(Sender,#{op => status}),
    [SenderCapture]=maps:get(captures,SenderFinal),
    io:format("Sender: ~p~nReceivers: ~p~n",[maps:without([error],SenderCapture),[maps:without([error],F) || F <- Final]]),
    WorstMean=lists:max([M || {_,Ms} <- Rows,M <- Ms]),
    Faults=case Skew of
        0 -> lists:sum([maps:get(K,F) || F <- Final,K <- [late,rejected,jumps]]);
        _ -> lists:sum([maps:get(K,F)-maps:get(K,W) || {F,W} <- lists:zip(Final,Warm),K <- [late,rejected,jumps]])
    end,
    Overflows=lists:sum([maps:get(early,F)-maps:get(early,W) || {F,W} <- lists:zip(Final,Warm)]),
    Missing=lists:sum([maps:get(missing_frames,F)-maps:get(missing_frames,W) || {F,W} <- lists:zip(Final,Warm)]),
    Needs=[begin {ok,#{speakers := [N]}}=ba_audio_engine:command(R,#{op => response}),maps:get(mean_ms,N,undefined) end || R <- [R1,R2]],
    case Loss of
        0 -> ok;
        _ -> io:format("Loss ~p%: sender dropped ~p first transmissions and resent ~p; receivers recovered ~p~n",
            [Loss,maps:get(test_dropped,SenderCapture),maps:get(retransmits,SenderCapture),
             [maps:get(recovered,F) || F <- Final]])
    end,
    %% Two-way clock probe (PLAN "Playback clock"): every engine here maps the
    %% same host clock to the same Session time, so a correct exchange finds
    %% the sender's clock within the round trip of the receiver's.
    Timing=[maps:get(timing,F,#{}) || F <- Final],
    io:format("Clock probe: ~p~nNeeded Response time, mean ms: ~w~n",[Timing,Needs]),
    %% Offsets are the sender's clock minus the receiver's: -Skew for receiver 2.
    %% The applied offset follows a median of the last 8 s: within 0.5 ms.
    Probed=lists:all(fun({#{samples := N,offset_session_us := O,applied_offset_us := A,rtt_min_us := R},Expected}) ->
                         N>=2*Seconds andalso abs(O-Expected)=<R+50 andalso abs(A-Expected)=<500;
                        (_) -> false end,lists:zip(Timing,[0,-Skew*1000])),
    SameNeed=case Needs of [N1,N2] when is_integer(N1),is_integer(N2) -> abs(N1-N2)=<2;_ -> false end,
    %% The pass mark was set on the Mac. Windows' IAudioClock readings are
    %% coarser: receivers there sit at 200-335 us (PROGRESS 2026-11-27).
    Mark=case os:type() of {win32,_} -> 500.0;_ -> 100.0 end,
    case WorstMean<Mark andalso Faults=:=0 andalso Overflows=:=0 andalso (Delay=/=5000 orelse Missing=:=0) andalso Probed andalso SameNeed of
        true -> io:format("PASS: worst mean scheduling error ~.1f us; no late, rejected or re-positioned audio; "
                          "clock probe agrees~n",[WorstMean]),halt(0);
        false -> io:format("FAIL: worst mean scheduling error ~.1f us; late+rejected+jumps ~p; early ~p; missing frames ~p; clock probe ~p; same need ~p~n",
                           [WorstMean,Faults,Overflows,Missing,Probed,SameNeed]),halt(1)
    end.

start(Engine,OffsetMs) -> start(Engine,OffsetMs,null).
start(Engine,OffsetMs,Output) ->
    Clock=fun(Monotonic) -> Monotonic+erlang:time_offset(nanosecond)+OffsetMs*1000000 end,
    {ok,Pid}=ba_audio_engine:start_link(#{executable => Engine,clock => Clock,output => Output}),Pid.

%% Full native ICE/SRTP/decode/render path, with no OS output device.
null_output_check(Engine) ->
    Clock=fun(M) -> M+erlang:time_offset(nanosecond) end,
    Devices=[begin {ok,P}=ba_audio_engine:start_link(#{executable => Engine,clock => Clock,output => null}),P end || _ <- [1,2]],
    [Sender,Receiver]=Devices,
    try
        [{ok,#{output_backend := <<"null">>}}=ba_audio_engine:command(P,#{op => hello}) || P <- Devices],
        Key=crypto:strong_rand_bytes(30),Ssrc=rand:uniform(16#7fffffff),
        Conn=link(Sender,Receiver,1),
        {ok,#{input_rate := Rate}}=ba_audio_engine:command(Sender,#{op => start_capture,source => <<"tone">>,ssrc => Ssrc,key => Key}),
        receive {ba_audio_engine,Sender,#{event := <<"capture_started">>}} -> ok after 3000 -> error(no_capture) end,
        %% Exercise stop/restart too, so no sink thread survives its output.
        [begin
            {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Sender,#{op => capture_index,ssrc => Ssrc}),
            {ok,#{output_rate := 48000}}=ba_audio_engine:command(Receiver,#{op => start_speaker,ssrc => Ssrc,rate => Rate,
                position => Position,delay_ms => 200,key => Key,gain => 1.0,packet_index => Index}),
            route(Sender,Ssrc,[Conn]),timer:sleep(1500),
            #{packets := Packets}=speaker(Receiver),true=Packets>100,
            {ok,#{speaker := #{peak_db := Peak}}}=ba_audio_engine:command(Receiver,#{op => levels}),true=Peak> -30,
            {ok,_}=ba_audio_engine:command(Receiver,#{op => stop_speaker,ssrc => Ssrc}),
            {ok,#{output_rate := 0,speakers := []}}=ba_audio_engine:command(Receiver,#{op => status})
        end || _ <- [1,2]],
        io:format("PASS: null output decoded, rendered and metered SRTP tone; output stop/restart passed~n")
    after [gen_server:stop(P) || P <- Devices] end.

%% The speaker recorder: a tone through the full native path into a float WAV,
%% checked against the engine's own report and the file's bytes.
recording_check(Engine) ->
    Clock=fun(M) -> M+erlang:time_offset(nanosecond) end,
    [Sender,Receiver]=Devices=[begin {ok,P}=ba_audio_engine:start_link(#{executable => Engine,clock => Clock,output => null}),P end || _ <- [1,2]],
    Dir=case [D || D <- [os:getenv("TMPDIR"),os:getenv("TEMP"),"/tmp"],D=/=false] of [D1|_] -> D1 end,
    Path=list_to_binary(filename:join(Dir,"ba-record-check-"++integer_to_list(erlang:unique_integer([positive]))++".wav")),
    Sidecar= <<Path/binary,".json">>,
    try
        {error,_}=ba_audio_engine:command(Receiver,#{op => record_stop}),
        {error,_}=ba_audio_engine:command(Receiver,#{op => record_start,path => <<"/nonexistent-folder/x.wav">>}),
        {ok,_}=ba_audio_engine:command(Receiver,#{op => record_start,path => Path}),
        {error,_}=ba_audio_engine:command(Receiver,#{op => record_start,path => Path}),
        Key=crypto:strong_rand_bytes(30),Ssrc=rand:uniform(16#7fffffff),
        Conn=link(Sender,Receiver,1),
        {ok,#{input_rate := Rate}}=ba_audio_engine:command(Sender,#{op => start_capture,source => <<"tone">>,ssrc => Ssrc,key => Key}),
        receive {ba_audio_engine,Sender,#{event := <<"capture_started">>}} -> ok after 3000 -> error(no_capture) end,
        {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Sender,#{op => capture_index,ssrc => Ssrc}),
        {ok,#{output_rate := 48000}}=ba_audio_engine:command(Receiver,#{op => start_speaker,ssrc => Ssrc,rate => Rate,
            position => Position,delay_ms => 200,key => Key,gain => 1.0,packet_index => Index}),
        route(Sender,Ssrc,[Conn]),timer:sleep(3000),
        {ok,#{frames := Frames,rate := 48000,dropped_frames := 0,discontinuities := 0,rate_changed := false,clipped := 0,
              first_session_ns := First,peak := Peak}}=ba_audio_engine:command(Receiver,#{op => record_stop}),
        true=is_integer(First),
        {error,_}=ba_audio_engine:command(Receiver,#{op => record_stop}),
        %% The file: header, then the engine's frames, a 0.25 tone in the steady part.
        {ok,File}=file:read_file(Path),
        <<"RIFF",Riff:32/little,"WAVEfmt ",18:32/little,3:16/little,2:16/little,48000:32/little,384000:32/little,8:16/little,32:16/little,0:16/little,
          "fact",4:32/little,Frames:32/little,"data",Data:32/little,Samples/binary>>=File,
        Data=Frames*8,Data=byte_size(Samples),Riff=byte_size(File)-8,
        true=Frames>120000 andalso Frames<160000,
        Floats=[F || <<F:32/float-little>> <= Samples],
        FilePeak=lists:max([abs(F) || F <- Floats]),
        true=abs(FilePeak-Peak)<1.0e-6 andalso Peak>0.2 andalso Peak<0.3,
        Last=lists:nthtail(length(Floats)-96000,Floats),
        Rms=math:sqrt(lists:sum([F*F || F <- Last])/length(Last)),
        true=abs(Rms-0.25/math:sqrt(2))<0.01,
        {ok,Json}=file:read_file(Sidecar),
        {match,_}=re:run(Json,"\"frames\":"++integer_to_list(Frames)),
        io:format("PASS: recorded ~p frames of the speaker mix; peak ~.3f, tone rms ~.3f; no drops or discontinuities~n",[Frames,Peak,Rms])
    after
        [gen_server:stop(P) || P <- Devices],
        file:delete(Path),file:delete(Sidecar)
    end.

forwarding(Engine) ->
    [A,B,C,D]=Devices=[start(Engine,Offset) || Offset <- [100,0,0,0]],
    true=register(ba_gossip,self()),
    try
        Key=crypto:strong_rand_bytes(30),Ssrc=rand:uniform(16#7fffffff),
        AB=link(A,B,1),AC=link(A,C,2),BD=link(B,D,3),CD=link(C,D,4),
        {ok,#{input_rate := Rate}}=ba_audio_engine:command(A,#{op => start_capture,source => <<"tone">>,ssrc => Ssrc,key => Key}),
        receive {ba_audio_engine,A,#{event := <<"capture_started">>}} -> ok after 3000 -> error(capture_not_started) end,
        {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(A,#{op => capture_index,ssrc => Ssrc}),
        [begin {ok,_}=ba_audio_engine:command(R,#{op => start_speaker,ssrc => Ssrc,rate => Rate,key => Key,
            packet_index => Index,position => Position,delay_ms => 200,gain => 0.0001,owner => <<"first">>}) end || R <- [B,C,D]],
        {ok,_}=ba_audio_engine:command(D,#{op => start_speaker,ssrc => Ssrc,rate => Rate,key => Key,
            packet_index => Index,position => Position,delay_ms => 200,gain => 0.0001,owner => <<"second">>}),
        {error,_}=ba_audio_engine:command(D,#{op => start_speaker,ssrc => Ssrc,rate => Rate,key => crypto:strong_rand_bytes(30),
            packet_index => Index,position => Position,delay_ms => 200,gain => 0.0001,owner => <<"wrong">>}),
        forward_route(B,Ssrc,[BD]),forward_route(C,Ssrc,[CD]),
        PeerB=binary:copy(<<"B">>,64),PeerC=binary:copy(<<"C">>,64),
        AttemptB=binary:copy(<<"1">>,32),AttemptC=binary:copy(<<"2">>,32),
        Feed1=ba_stream_routing:track(B,Ssrc,203,{PeerB,<<"music">>,AttemptB},#{}),
        Feed2=ba_stream_routing:track(C,Ssrc,204,{PeerC,<<"music">>,AttemptC},Feed1),
        route(A,Ssrc,[AB,AC]),
        {Held,StandbyPeer}=await_routing_hold(D,Feed2,now_ms()+6000),
        Standby=case StandbyPeer of PeerB -> B;PeerC -> C end,
        {ok,#{packet_index := ForwardIndex,position := ForwardPosition}}=
            ba_audio_engine:command(B,#{op => receiver_index,ssrc => Ssrc}),
        true=ForwardIndex>=Index andalso ForwardPosition>=Position,
        Primary=case Standby of B -> C;C -> B end,
        forward_route(Standby,Ssrc,[]),
        check_single_feed(D),
        _=ba_stream_routing:remove(Primary,Held),
        receive {'$gen_cast',{direct,StandbyPeer,<<"observation:music">>,#{<<"observation">> := <<"needed">>}}} -> ok
        after 1000 -> error(standby_not_resumed) end,
        forward_route(Standby,Ssrc,[case Standby of B -> BD;C -> CD end]),
        forward_route(Primary,Ssrc,[]),
        {ok,_}=ba_audio_engine:command(D,#{op => stop_speaker,ssrc => Ssrc,owner => <<"first">>}),
        check_single_feed(D),
        timer:sleep(1500),
        #{timing := #{samples := Samples,applied_offset_us := Offset}}=speaker(D),
        true=Samples>=2 andalso abs(Offset-100000)<5000,
        {ok,_}=ba_audio_engine:command(D,#{op => stop_speaker,ssrc => Ssrc,owner => <<"second">>}),
        {ok,#{speakers := []}}=ba_audio_engine:command(D,#{op => status}),
        io:format("PASS: four engines forwarded audio; routing emitted hold and resume; test applied the route changes~n")
    after
        unregister(ba_gossip),
        [gen_server:stop(P) || P <- Devices]
    end.

await_routing_hold(Receiver,State,Deadline) ->
    Wait=remaining(Deadline,no_hold_from_real_packets),
    receive
        {ba_audio_engine,Receiver,#{event := <<"duplicate_observations">>,observations := Rows}} ->
            Next=ba_stream_routing:observe(Rows,State),
            receive {'$gen_cast',{direct,Peer,<<"observation:music">>,#{<<"observation">> := <<"duplicate">>}}} -> {Next,Peer}
            after 0 -> await_routing_hold(Receiver,Next,Deadline) end
    after Wait -> error(no_hold_from_real_packets) end.

forward_route(Engine,Ssrc,Connections) ->
    {ok,_}=ba_audio_engine:command(Engine,#{op => forward_route,ssrc => Ssrc,conns => Connections}).

routing(Engine) ->
    Sender=start(Engine,0),Receiver=start(Engine,0),
    try
        Key=crypto:strong_rand_bytes(30),Ssrc=rand:uniform(16#7fffffff),
        Tx1=link(Sender,Receiver,1),Tx2=link(Sender,Receiver,2),
        {ok,#{input_rate := Rate}}=ba_audio_engine:command(Sender,#{op => start_capture,source => <<"tone">>,ssrc => Ssrc,key => Key}),
        receive {ba_audio_engine,Sender,#{event := <<"capture_started">>}} -> ok
        after 3000 -> error(capture_not_started) end,
        {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Sender,#{op => capture_index,ssrc => Ssrc}),
        {ok,_}=ba_audio_engine:command(Receiver,#{op => start_speaker,ssrc => Ssrc,rate => Rate,key => Key,
            packet_index => Index,position => Position,delay_ms => 200,gain => 0.0001}),
        Inputs=#{201 => Tx1,202 => Tx2},
        {Feed,[]}=ba_audio_feed:inputs(Inputs,now_ms(),ba_audio_feed:new(Ssrc)),
        route(Sender,Ssrc,[Tx1,Tx2]),
        {Held,Standby}=await_hold(Receiver,Feed,now_ms()+6000),
        PrimaryRx=maps:get(primary,Held),Primary=maps:get(PrimaryRx,Inputs),
        [StandbyRx]=maps:keys(maps:remove(PrimaryRx,Inputs)),
        route(Sender,Ssrc,[Primary]),
        check_single_feed(Receiver),
        %% Invoke the planned probe without waiting five seconds. The same
        %% ICE connection must work after hold, while the first is still live.
        {_,[{resume,Standby}]}=ba_audio_feed:probe(Held,maps:get(probe_at,Held)),
        {ok,#{internal_ns := Since}}=ba_audio_engine:command(Receiver,#{op => clock}),
        route(Sender,Ssrc,[Primary,Standby]),
        await_pair(Receiver,PrimaryRx,StandbyRx,Since,now_ms()+1500),
        route(Sender,Ssrc,[Standby]),
        check_single_feed(Receiver),
        io:format("PASS: real duplicate packets selected one ICE path; the held path resumed without reconnecting~n")
    after
        gen_server:stop(Receiver),
        gen_server:stop(Sender)
    end.

await_hold(Receiver,Feed,Deadline) ->
    Wait=remaining(Deadline,no_hold_from_real_packets),
    receive
        {ba_audio_engine,Receiver,#{event := <<"duplicate_observations">>,observations := Rows}} ->
            case ba_audio_feed:observe(Rows,now_ms(),Feed) of
                {Next,[{hold,Standby}]} -> {Next,Standby};
                {Next,[]} -> await_hold(Receiver,Next,Deadline)
            end
    after Wait -> error(no_hold_from_real_packets) end.

check_single_feed(Receiver) ->
    timer:sleep(100), % Drain packets already sent on the held connection.
    #{packets := Packets,duplicates := Duplicates}=speaker(Receiver),
    timer:sleep(150),
    case speaker(Receiver) of
        #{packets := More,duplicates := Duplicates} when More>Packets -> ok;
        Other -> error({single_feed_not_confirmed,maps:with([packets,duplicates],Other)})
    end.

await_pair(Receiver,A,B,Since,Deadline) ->
    Wait=remaining(Deadline,held_feed_did_not_return),
    receive
        {ba_audio_engine,Receiver,#{event := <<"duplicate_observations">>,observations := Rows}} ->
            case lists:any(fun
                (#{conn := C,first_conn := F,arrival_ns := At}) when At>=Since ->
                    (C=:=A andalso F=:=B) orelse (C=:=B andalso F=:=A);
                (_) -> false
            end,Rows) of
                true -> ok;
                false -> await_pair(Receiver,A,B,Since,Deadline)
            end
    after Wait -> error(held_feed_did_not_return) end.

remaining(Deadline,Error) ->
    case Deadline-now_ms() of Left when Left>0 -> Left;_ -> error(Error) end.

speaker(Engine) ->
    {ok,#{speakers := [Speaker]}}=ba_audio_engine:command(Engine,#{op => status}),Speaker.
route(Engine,Ssrc,Connections) ->
    {ok,_}=ba_audio_engine:command(Engine,#{op => route,ssrc => Ssrc,conns => Connections}).
now_ms() -> erlang:monotonic_time(millisecond).

sample(T,Sender,R1,R2) ->
    timer:sleep(2000),
    {ok,#{captures := [C]}}=ba_audio_engine:command(Sender,#{op => status}),
    Rs=[begin {ok,#{speakers := [S]}}=ba_audio_engine:command(R,#{op => status}),S end || R <- [R1,R2]],
    Err=fun(#{error := #{mean_us := M,max_us := X}}) -> io_lib:format("~8.1f / ~8.1f",[float(M),float(X)]) end,
    io:format("~6B  ~-24s ~-36s ~-36s~n",[T+2,Err(C)|[[Err(S),io_lib:format("  ~B ~B",[maps:get(missing_frames,S),maps:get(late,S)])] || S <- Rs]]),
    {T,[maps:get(mean_us,maps:get(error,X)) || X <- [C|Rs]]}.

%% An ICE connection sender -> receiver: descriptions exchanged as Erlang
%% does through the Session; returns the sender's connection once connected.
link(Sender,Receiver,N) ->
    Tx=100+N,Rx=200+N,
    {ok,_}=ba_audio_engine:command(Receiver,#{op => connect,conn => Rx}),
    RxDescription=description(Receiver,Rx),
    {ok,_}=ba_audio_engine:command(Sender,#{op => connect,conn => Tx}),
    {ok,_}=ba_audio_engine:command(Sender,#{op => remote,conn => Tx,description => RxDescription}),
    {ok,_}=ba_audio_engine:command(Receiver,#{op => remote,conn => Rx,description => description(Sender,Tx)}),
    connected(Sender,Tx),Tx.
description(Engine,Conn) ->
    receive {ba_audio_engine,Engine,#{event := <<"ice_description">>,conn := Conn,description := D}} -> D
    after 5000 -> io:format("FAIL: no ICE description~n"),halt(1) end.
connected(Engine,Conn) ->
    receive
        {ba_audio_engine,Engine,#{event := <<"ice_state">>,conn := Conn,state := State}} when State=:= <<"connected">>;State=:= <<"completed">> -> ok;
        {ba_audio_engine,Engine,#{event := <<"ice_state">>,conn := Conn,state := <<"failed">>}} -> io:format("FAIL: ICE failed~n"),halt(1)
    after 10000 -> io:format("FAIL: ICE did not connect~n"),halt(1) end.

option(Name,[Name,Value|_],Default) when is_integer(Default) -> list_to_integer(Value);
option(Name,[Name,Value|_],_) -> Value;
option(Name,[_|T],Default) -> option(Name,T,Default);
option(_,[],Default) -> Default.
