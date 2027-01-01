%% Session controller for the Device audio engine. Erlang decides; the
%% engine executes: commands are maps sent with term_to_binary/1 over
%% {packet,4}, replies and events come back as terms. No audio crosses this
%% port. If the engine crashes, this process stops with its crash report, which is
%% logged and posted in full to Session chat (development choice, owner
%% 2026-11-20), once per Session for the Devices sharing it. An engine that was
%% asked to stop is a debug entry. See docs/AUDIO_ENGINE.md.
-module(ba_audio_engine).
-behaviour(gen_server).
-export([start_link/0,start_link/1,ensure/0,command/2,hold_clock/1,command/3,send_command/2,available/0,executable/0,program/1]).
-export([output_correction_ms/0,set_output_correction/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).

-define(MAX_PPM,500).
%% A sending Device whose engine clock disagrees with Session time by more than
%% this re-anchors it at the next reading (a host clock that stopped or jumped,
%% e.g. in sleep, would otherwise stamp every packet hours in the past).
-define(STEP_NS,250000000).
%% A probe slower than this was delayed by a busy VM (on iPhone the VM shares the
%% app's CPU with the UI): its midpoint is not the engine's time; skip it.
-define(MAX_PROBE_NS,5000000).
%% Each mapping uses the fastest of this many probes: a round trip's midpoint
%% misses the engine's time by up to half of it (on Windows the port's round
%% trip varies from 0.2 to over 1 ms).
-define(PROBES,5).
%% After a hold, take up the difference as slowly as after an ordinary reading.
-define(AFTER_HOLD_MS,300000).
-define(CHAT_LIMIT,4000).

%% One controller per Session shares the Device engine through ba_audio_device.
%% ensure/0 starts the controller on first use. It is
%% not restarted automatically, so a crash stays visible until audio is needed again.
%% Calibration's output correction, in ms (engine.cpp, output_correction): saved
%% on this Device and given to every engine it starts. It belongs to the output
%% device it was measured on; one value per Device for now.
%% Earlier releases saved a relative round offset as a hardware delay.
%% It has no Session identity, so it cannot safely be reused on rejoin.
output_correction_ms() ->
    case swarm_settings:get(output_correction_round,null) of
        null -> swarm_settings:get(output_correction_ms,0);
        _ -> 0
    end.
set_output_correction(Ms) when is_number(Ms),Ms >= -1000,Ms =< 1000 ->
    ok=swarm_settings:put(output_correction_ms,Ms),
    ok=swarm_settings:put(output_correction_round,null),
    %% A maintenance command can come from an idle tab: every Session of this
    %% Device has its own context in the engine.
    [{ok,_}=command(Engine,#{op => output_correction,ns => round(Ms*1.0e6)}) || Engine <- swarm_session_scope:all(?MODULE)],
    ok;
set_output_correction(_) -> {error,<<"The correction must be a number of ms within 1 s.">>}.
start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,#{owner => undefined},[]).
ensure() ->
    ok=ba_audio_sup:ensure_started(),
    case supervisor:start_child(swarm_session_scope:ref(ba_audio_sup),
            #{id => ?MODULE,start => {?MODULE,start_link,[]},restart => temporary}) of
        {ok,Pid} -> {ok,Pid};
        {error,{already_started,Pid}} -> {ok,Pid};
        {error,already_present} ->
            _=supervisor:delete_child(swarm_session_scope:ref(ba_audio_sup),?MODULE),ensure();
        Error -> Error
    end.
available() -> ba_audio_engine_transport:target()=/=program orelse filelib:is_regular(executable()).

%% A standalone engine (tests, measurements). Options: owner (receives
%% {ba_audio_engine,Pid,Event} for events no stream claims), executable
%% (defaults to executable/0), clock (fun from Erlang monotonic ns to Session ns
%% or unavailable; defaults to the Session clock).
start_link(Opts) -> gen_server:start_link(?MODULE,Opts#{owner => maps:get(owner,Opts,self())},[]).
%% Returns {ok,Reply} or {error,Text}; Reply is the engine's map without id/op/event.
command(Pid,Command) -> command(Pid,Command,5000).
command(Pid,Command,Timeout) ->
    swarm_stall:measure({?MODULE,command,3},fun() -> gen_server:call(Pid,{command,Command},Timeout) end).
%% For commands that may wait on the user (an OS permission prompt): the reply
%% arrives later; match it with gen_server:check_response/2.
send_command(Pid,Command) -> gen_server:send_request(Pid,{command,Command}).
%% While the calling process lives, the engine's clock keeps an even pace: no
%% gradual correction towards Session time. A calibration round needs this.
hold_clock(Pid) -> gen_server:call(Pid,hold_clock).
%% The most recent native batch, or undefined before any SRTP rejections.

executable() ->
    case swarm_settings:env("BA_AUDIO_ENGINE") of
        %% Source-tree runtimes (CLI, Web UI): ba_device is built at
        %% builds/intermediates/control/default/lib/ba_device; apps set the variable.
        false -> program(filename:absname(filename:join([code:lib_dir(ba_device),"..","..","..","..",".."])));
        Path -> Path
    end.
%% The engine built into a builds/ folder (CLI/ba_audio_engine, .exe on Windows).
program(Builds) ->
    filename:join([Builds,"Audio","ba_audio_engine"++case os:type() of {win32,_} -> ".exe";_ -> "" end]).

init(Opts) ->
    process_flag(trap_exit,true),
    %% Only the Session controller publishes into the local graph. Standalone engines
    %% report snapshots to their explicit owner, like their other events.
    case maps:get(owner,Opts) of
        undefined ->
            _=swarm_published_state:open(ba_audio_connection_stats),
            _=swarm_published_state:subscribe(clock_synced);
        _ -> ok
    end,
    Target=ba_audio_engine_transport:target(),
    %% Read here, in the Device's scope: the VM's process launches the engine.
    Options=Opts#{executable => maps:get(executable,Opts,executable()),
                  output => maps:get(output,Opts,swarm_settings:app(audio_output,device))},
    {Kind,Port,Crash}=case maps:get(owner,Opts) of
        undefined -> ba_audio_device:attach(Target,Options);
        _ -> ba_audio_engine_transport:connect(Target,Options)
    end,
    S=#{port => Port,kind => Kind,target => Target,owner => maps:get(owner,Opts),crash_file => Crash,next => 1,calls => #{},revision => 0,
        clock => maps:get(clock,Opts,fun session_time/1)},
    %% An in-process engine (iOS) takes the app down when it crashes; its report
    %% waits in the crash file for the next launch.
    case is_list(Crash) andalso filelib:is_regular(Crash) of
        true -> report(iolist_to_binary(["Audio engine crashed in the previous run.\n",crash_text(Crash)]));
        false -> ok
    end,
    {ok,#{version := 1}=Hello}=sync(ba_audio_engine_transport:hello(Target),S),
    %% An old binary ignores unknown arguments: never let a null-output test
    %% silently use hardware. Confirm before creating any speakers/captures.
    case maps:get(output,Opts,swarm_settings:app(audio_output,device)) of
        null ->
            case maps:get(output_backend,Hello,undefined) of
                <<"null">> -> ok;
                _ -> error(null_output_unavailable_rebuild_audio_engine)
            end;
        device -> ok
    end,
    Fraction=swarm_settings:app('secondary-switch-fraction',0.2),
    case is_number(Fraction) andalso Fraction>=0 andalso Fraction=<1 of
        true -> ok;
        false -> error({invalid_secondary_switch_fraction,Fraction})
    end,
    PacketWait=swarm_settings:app(audio_packet_wait_experiment,false),
    case is_boolean(PacketWait) of
        true -> ok;
        false -> error({invalid_audio_packet_wait_experiment,PacketWait})
    end,
    BatchMs=swarm_settings:app(audio_packet_batch_ms,20),
    case is_integer(BatchMs) andalso BatchMs>=0 andalso BatchMs=<1000 of
        true -> ok;
        false -> error({invalid_audio_packet_batch_ms,BatchMs})
    end,
    {ok,_}=sync(#{op => recovery_config,fraction => Fraction,
                 packet_wait_experiment => PacketWait,packet_batch_ms => BatchMs},S),
    {ok,_}=sync(#{op => output_correction,ns => round(output_correction_ms()*1.0e6)},S),
    case Kind of
        shared -> {ok,_}=sync(#{op => session_alignment,ns => round(ba_session_alignment:ms()*1.0e6)},S);
        _ -> ok
    end,
    S1=map_clock(first,S#{listeners => #{}}),
    %% A new Session controller must receive the current output hold even if
    %% playback intent did not change.
    [Pid ! payload_ready || maps:get(owner,Opts)=:=undefined,
        Pid <- [swarm_session_scope:whereis(ba_stream_host)],is_pid(Pid)],
    erlang:send_after(1000,self(),trace_watchdog),
    {ok,S1#{trace_at => erlang:monotonic_time(millisecond),trace_counts => #{}}}.

handle_call(hold_clock,{Holder,_},S) ->
    [demonitor(Old,[flush]) || #{clock_held := Old} <- [S]],
    {reply,ok,clock_probe(1,[],?AFTER_HOLD_MS,S#{clock_held => monitor(process,Holder)})};
handle_call(target,_,S) -> {reply,maps:get(target,S),S};
handle_call({command,C},{Caller,_}=From,#{next := Id}=S) ->
    send(C#{id => Id},S),
    case C of
        #{op := StopOp,ssrc := StopStream} when StopOp=:=stop_capture;StopOp=:=stop_speaker ->
            swarm_trace:emit(<<"stream_stop_requested">>,#{stage => <<"control">>,ssrc => StopStream,description => atom_to_binary(StopOp)});
        #{op := hold_output,hold := Hold} ->
            swarm_trace:emit(<<"output_hold_changed">>,#{stage => <<"control">>,value => case Hold of true -> 1;false -> 0 end});
        _ -> ok
    end,
    %% Events about a stream or connection go to whoever started it.
    Captures=case C of
        #{op := start_capture,ssrc := Started} -> (maps:get(captures,S,#{}))#{Started => true};
        #{op := stop_capture,ssrc := Stopped} -> maps:remove(Stopped,maps:get(captures,S,#{}));
        _ -> maps:get(captures,S,#{})
    end,
    Listeners=case C of
        #{op := Op,ssrc := Ssrc} when Op=:=start_capture;Op=:=start_speaker -> (maps:get(listeners,S))#{{ssrc,Ssrc} => Caller};
        #{op := connect,conn := Conn} -> (maps:get(listeners,S))#{{conn,Conn} => Caller};
        _ -> maps:get(listeners,S)
    end,
    {noreply,S#{next := Id+1,calls := (maps:get(calls,S))#{Id => {caller,From}},listeners := Listeners,captures => Captures}}.
%% The Device's clock read UTC (swarm_clock, every few minutes or after a resume
%% or network change): map the engine's clock to it once. Nothing polls between.
handle_cast({session_alignment,Ms},S) ->
    {noreply,async(#{op => session_alignment,ns => round(Ms*1.0e6)},aligned,S)};
handle_cast({session_volume,V},S) ->
    {noreply,async(#{op => session_volume,volume => V},aligned,S)};
handle_cast({hush,Ms,Extend},S) -> {noreply,async(#{op => hush,ms => Ms,extend => Extend},aligned,S)};
handle_cast({turns,Turns},S) -> {noreply,async(#{op => turns,turns => Turns},aligned,S)};
handle_cast({chime,StartNs,Ms,Speakers,Notes},S) ->
    {noreply,async(#{op => chime,start_ns => StartNs,ms => Ms,speakers => Speakers,notes => Notes},aligned,
                   close_chime_later(StartNs,Ms,S))};
handle_cast({clock_synced,IntervalMs},S) -> {noreply,clock_probe(1,[],IntervalMs,S)};
handle_cast(_,S) -> {noreply,S}.

%% Outputs opened for a sound are closed when the last of them has ended.
handle_info(chime_done,S) -> {noreply,async(#{op => chime_done},aligned,maps:remove(chime_end,S))};
handle_info({published_state,_,clock_synced,IntervalMs},S) -> handle_cast({clock_synced,IntervalMs},S);
handle_info(trace_watchdog,#{trace_at := Last}=S) ->
    erlang:send_after(1000,self(),trace_watchdog),Now=erlang:monotonic_time(millisecond),
    case Now-Last>=3000 andalso not maps:get(trace_stalled,S,false) of
        true -> swarm_trace:emit(<<"engine_report_stalled">>,#{stage => <<"engine">>,confidence => <<"suspected">>,value => Now-Last});
        false -> ok
    end,
    {noreply,S#{trace_stalled => Now-Last>=3000}};
handle_info({Port,{audio_event,E}},#{port := Port}=S) -> {noreply,event(E,S)};
handle_info({'DOWN',Ref,process,_,_},#{clock_held := Ref}=S) ->
    {noreply,clock_probe(1,[],?AFTER_HOLD_MS,maps:remove(clock_held,S))};
handle_info({Port,closed},#{port := Port}=S) -> {stop,native_engine_closed,maps:remove(port,S)};
handle_info({'DOWN',_,process,Port,Reason},#{port := Port}=S) -> {stop,{audio_device,Reason},maps:remove(port,S)};
handle_info({Port,{data,B}},#{port := Port}=S) -> {noreply,event(binary_to_term(B),S)};
handle_info({tcp,Port,B},#{port := Port}=S) -> {noreply,event(binary_to_term(B),S)};
handle_info({tcp_closed,Port},#{port := Port}=S) -> {stop,native_engine_closed,maps:remove(port,S)};
%% Clock probes are ordinary asynchronous commands: the engine may be busy
%% (an OS permission prompt can hold a command for minutes) and this process
%% must keep serving meanwhile.
handle_info({Port,{exit_status,Status}},#{port := Port}=S) -> handle_info({Port,{exit_status,Status,1}},S);
handle_info({Port,{exit_status,Status,Served}},#{port := Port,crash_file := Crash}=S) ->
    swarm_trace:emit(<<"engine_exited">>,#{stage => <<"engine">>,value => Status}),
    exited(Status,Served,Crash),
    {stop,{native_engine_exit,Status},maps:remove(port,S)};
handle_info({'EXIT',Port,Reason},#{port := Port}=S) -> {stop,{native_engine_port,Reason},maps:remove(port,S)};
handle_info(_,S) -> {noreply,S}.

close_chime_later(StartNs,Ms,S) ->
    Wait=case swarm_clock:session_time(erlang:monotonic_time(nanosecond)) of
        {ok,Now} -> max(0,(StartNs-Now) div 1000000)+Ms+1500;
        _ -> Ms+10000
    end,
    End=max(erlang:monotonic_time(millisecond)+Wait,maps:get(chime_end,S,0)),
    case S of #{chime_timer := Old} -> _ = erlang:cancel_timer(Old);_ -> ok end,
    S#{chime_end => End,chime_timer => erlang:send_after(End,self(),chime_done,[{abs,true}])}.

terminate(_,#{kind := shared,port := Port}) -> ba_audio_device:detach(Port);
terminate(_,#{kind := Kind,port := Port}) -> ba_audio_engine_transport:close(Kind,Port);
terminate(_,_) -> ok.

%% Endpoint capabilities and pending stream keys stay out of OTP crash reports.
format_status(Status) -> maps:map(fun
    (state,S) -> maps:without([target,calls],S);
    (log,_) -> [];
    (_,_) -> redacted
end,Status).

send(C,#{kind := shared,port := Port}) -> ba_audio_device:send(Port,C);
send(C,#{kind := Kind,port := Port}) -> ba_audio_engine_transport:send(Kind,Port,C).

event(#{id := Id}=E,#{calls := Calls}=S) ->
    case E of
        #{event := <<"error">>,op := Op} -> swarm_trace:emit(<<"engine_command_failed">>,#{stage => <<"control">>,description => case Op of A when is_atom(A) -> atom_to_binary(A);B when is_binary(B) -> B end});
        _ -> ok
    end,
    {Pending,Rest}=maps:take(Id,Calls),
    replied(Pending,reply(E),S#{calls := Rest});
event(#{event := <<"connection_snapshot">>,connections := Rows}=E,#{owner := undefined}=S) when is_list(Rows) ->
    Audio=with_late_share(maps:get(audio,E,#{}),maps:get(speakers,S,[])),
    ba_stream_history:sample(Audio),
    Counts=ba_audio_trace:sample(Audio,maps:get(trace_counts,S,#{})),
    Now=erlang:monotonic_time(millisecond),
    case maps:get(trace_stalled,S,false) of
        true -> swarm_trace:emit(<<"engine_report_resumed">>,#{stage => <<"engine">>,value => Now-maps:get(trace_at,S,Now)});
        false -> ok
    end,
    Progress=maps:get(callbacks,Audio,0),OldProgress=maps:get(trace_callbacks,S,Progress),
    Waiting=case maps:get(speakers,Audio,[])=/=[] andalso Progress=:=OldProgress of
        true -> maps:get(trace_output_wait,S,Now);false -> Now end,
    case Now-Waiting>=2000 andalso not maps:get(trace_output_stalled,S,false) of
        true -> swarm_trace:emit(<<"output_callbacks_stalled">>,#{stage => <<"hardware">>,confidence => <<"suspected">>,value => Now-Waiting});
        false -> ok
    end,
    ok=ba_audio_trace:engine_stall(Audio),
    ok=swarm_published_state:publish(ba_audio_connection_stats,
        #{engine => self(),connections => Rows,audio => Audio,
          on_air => maps:size(maps:get(captures,S,#{}))>0},self()),
    S#{speakers => maps:get(speakers,Audio,[]),trace_at => Now,trace_counts => Counts,trace_stalled => false,trace_callbacks => Progress,
       trace_output_wait => Waiting,trace_output_stalled => Now-Waiting>=2000};
event(#{event := <<"audio_notice">>,reason := Reason}=E,S) ->
    swarm_trace:emit(Reason,#{stage => <<"hardware">>,description => maps:get(description,E,<<>>),value => maps:get(value,E,0)}),S;
event(#{event := Kind}=E,#{owner := Owner}=S)
        when Kind=:=<<"duplicate_observations">>;Kind=:=<<"input_stalled">>;Kind=:=<<"input_source">> ->
    Target=case Owner of
        undefined -> swarm_session_scope:whereis(ba_stream_host);
        _ -> Owner
    end,
    [Target ! {ba_audio_engine,self(),E} || is_pid(Target)],
    S;
%% A volume key pressed on this computer moves the Session's volume a step.
event(#{event := <<"volume_key">>,step := Step},S) when Step=:=1;Step=:=-1 ->
    [ba_session_volume:step(Step) || swarm_session_scope:whereis(ba_session_volume)=/=undefined],S;
%% The shell knows no streams: every capture hears it; the system capture acts.
event(#{event := <<"capture_output_changed">>}=E,S) ->
    Listeners=maps:get(listeners,S),
    [Pid ! {ba_audio_engine,self(),E} || Ssrc <- maps:keys(maps:get(captures,S,#{})),{ok,Pid} <- [maps:find({ssrc,Ssrc},Listeners)]],
    S;
event(E,S) ->
    case E of
        #{event := <<"ice_state">>,state := State,conn := PathConn} when State=:=<<"failed">>;State=:=<<"disconnected">> ->
            swarm_trace:emit(<<"media_path_state">>,#{stage => <<"transport">>,value => PathConn,description => State});
        #{event := <<"capture_started">>,ssrc := Stream} ->
            swarm_trace:emit(<<"capture_started">>,#{stage => <<"capture">>,ssrc => Stream});
        _ -> ok
    end,
    Target=case E of
        #{ssrc := Ssrc} -> maps:get({ssrc,Ssrc},maps:get(listeners,S),maps:get(owner,S));
        #{conn := Conn} -> maps:get({conn,Conn},maps:get(listeners,S),maps:get(owner,S));
        _ -> maps:get(owner,S)
    end,
    case is_pid(Target) of true -> Target ! {ba_audio_engine,self(),E};false -> ok end,
    S.

%% Each speaker's share of late packets (percent) since the last push, a second
%% ago: its other counters are totals since the stream began.
with_late_share(#{speakers := Speakers}=Audio,Before) ->
    Old=maps:from_list([{Ssrc,Row} || #{ssrc := Ssrc}=Row <- Before]),
    Audio#{speakers := [Row#{late_share => late_share(Row,maps:get(maps:get(ssrc,Row,none),Old,#{}))} || Row <- Speakers]};
with_late_share(Audio,_) -> Audio.
late_share(Row,Old) ->
    %% A total that shrank belongs to a restarted player.
    New=fun(Key) -> N=maps:get(Key,Row,0),case N-maps:get(Key,Old,0) of D when D>=0 -> D;_ -> N end end,
    Late=New(late),
    100*Late div max(1,Late+New(packets)).

replied({caller,From},Reply,S) -> gen_server:reply(From,Reply),S;
replied({clock_probe,Sent,N,IntervalMs,Samples0},{ok,#{internal_ns := Internal,session_ns := Native}},S) ->
    Received=erlang:monotonic_time(nanosecond),
    Samples=case Received-Sent=<?MAX_PROBE_NS andalso (maps:get(clock,S))((Sent+Received) div 2) of
        Global when is_integer(Global) -> [{Received-Sent,Internal,Global,Native}|Samples0];
        _ -> Samples0
    end,
    case {N<?PROBES,lists:sort(Samples)} of
        {true,_} -> clock_probe(N+1,Samples,IntervalMs,S);
        {false,[]} -> S;
        {false,[{_,I,G,Nat}|_]} ->
            %% A gap this large is a fault, not drift: the host clock stopped
            %% (the Mac slept) or jumped. Slewing at ?MAX_PPM would take days.
            Step=is_integer(Nat) andalso abs(G-Nat)>?STEP_NS,
            [logger:notice("Audio clock stepped by ~b ms: this Device's engine was ~b ms off Session time",
                 [(G-Nat) div 1000000,abs(G-Nat) div 1000000]) || Step],
            async(clock_map(I,G,Nat,IntervalMs,Step,S),clock_mapped,S#{revision := maps:get(revision,S)+1})
    end;
replied(aligned,{ok,_},S) -> S;
replied(clock_mapped,{ok,_},S) -> S.

async(C,Pending,#{next := Id}=S) ->
    send(C#{id => Id},S),
    S#{next := Id+1,calls := (maps:get(calls,S))#{Id => Pending}}.

reply(#{event := <<"ok">>}=E) -> {ok,maps:without([id,op,event],E)};
reply(#{event := <<"error">>,error := Text}) -> {error,Text}.

%% Synchronous exchange before the gen_server loop runs (init, clock mapping).
%% Unsolicited events arriving meanwhile still reach the owner.
sync(C,#{port := Port,owner := Owner}=S) ->
    Id=make_ref_id(),
    send(C#{id => Id},S),
    sync_wait(Id,Port,Owner).
sync_wait(Id,Port,Owner) ->
    receive
        {Port,{audio_event,E}} -> sync_frame(E,Id,Port,Owner);
        {Port,closed} -> exit(native_engine_closed);
        {'DOWN',_,process,Port,Reason} -> exit({audio_device,Reason});
        {Port,{data,B}} -> sync_frame(binary_to_term(B),Id,Port,Owner);
        {tcp,Port,B} -> sync_frame(binary_to_term(B),Id,Port,Owner);
        {Port,{exit_status,_}}=Exit -> self() ! Exit,{error,engine_exited};
        {Port,{exit_status,_,_}}=Exit -> self() ! Exit,{error,engine_exited};
        {tcp_closed,Port}=Closed -> self() ! Closed,{error,engine_exited};
        {'EXIT',Port,Reason} -> exit({native_engine_connection,Reason})
    after 5000 -> exit(native_engine_timeout)
    end.
sync_frame(#{id := Id}=E,Id,_,_) -> reply(E);
sync_frame(E,Id,Port,Owner) -> [Owner ! {ba_audio_engine,self(),E} || is_pid(Owner)],sync_wait(Id,Port,Owner).
make_ref_id() -> -erlang:unique_integer([positive]).

%% ---- Clock mapping --------------------------------------------------------------
%% The engine maps its host clock to Session time. The first mapping uses the
%% fastest of five probes; later ones correct the rate towards Session time
%% over about five seconds, stepping only when it is more than ?STEP_NS off.
map_clock(first,S) ->
    case lists:sort([P || {ok,_,_,_}=P <- [probe(S) || _ <- lists:seq(1,?PROBES)]]) of
        [] -> S;
        [{ok,_Rtt,Internal,{Global,Native}}|_] ->
            Next=S#{revision := maps:get(revision,S)+1},
            {ok,_}=sync(clock_map(Internal,Global,Native,1,Next),Next),
            Next
    end.
%% One probe; its reply sends the next until the mapping is made.
clock_probe(N,Samples,IntervalMs,S) -> async(#{op => clock},{clock_probe,erlang:monotonic_time(nanosecond),N,IntervalMs,Samples},S).
%% The engine keeps Session time continuous and takes up the difference
%% evenly until the next reading (IntervalMs).
clock_map(Internal,Global,Native,IntervalMs,S) -> clock_map(Internal,Global,Native,IntervalMs,false,S).
clock_map(Internal,Global,Native,IntervalMs,Step,S) ->
    PPM=case Native of
        _ when Step -> 0.0;
        undefined -> 0.0;
        _ when is_map_key(clock_held,S) -> 0.0;
        _ -> float(max(-?MAX_PPM,min(?MAX_PPM,(Global-Native)/IntervalMs)))
    end,
    #{op => clock_map,internal_ns => Internal,session_ns => Global,correction_ppm => PPM,step => Step,revision => maps:get(revision,S)}.
probe(S) ->
    Sent=erlang:monotonic_time(nanosecond),
    {ok,#{internal_ns := Internal,session_ns := Native}}=sync(#{op => clock},S),
    Received=erlang:monotonic_time(nanosecond),
    case (maps:get(clock,S))((Sent+Received) div 2) of
        Global when is_integer(Global) -> {ok,Received-Sent,Internal,{Global,Native}};
        unavailable -> unavailable
    end.
session_time(Monotonic) ->
    case swarm_clock:session_time(Monotonic) of
        {ok,Global} -> Global;
        _ -> unavailable
    end.

%% ---- Crash reports ----------------------------------------------------------------
crash_text(File) ->
    case file:read_file(File) of
        {ok,Text} -> _=file:delete(File),Text;
        _ -> <<"No crash report was written (the engine exited without a fatal signal or exception).\n">>
    end.
%% Served: how many Devices this one speaks for (ba_audio_device), 0 for none.
exited(_,0,_) -> ok;
%% Asked to stop (128 + SIGHUP, SIGINT or SIGTERM), as when the computer shuts
%% down: no fault, so a debug entry.
exited(Status,_,_) when Status=:=129;Status=:=130;Status=:=143 ->
    logger:notice("Audio engine was asked to stop (status ~p)",[Status]),
    case swarm_session_scope:whereis(swarm_chat) of
        undefined -> ok;
        Chat -> Chat ! {swarm_debug_notice,<<"Audio engine was asked to stop.">>},ok
    end;
exited(Status,Served,Crash) ->
    Shared=case Served of 1 -> "";_ -> io_lib:format("It served ~p Devices here.~n",[Served]) end,
    report(iolist_to_binary([io_lib:format("Audio engine exited with status ~p.~n",[Status]),Shared,crash_text(Crash)])).
report(Report) -> logger:error("~ts",[Report]),post_chat(Report).

%% Session chat limits one entry to 4096 bytes; long reports go in parts.
post_chat(Report) ->
    case swarm_session_scope:whereis(swarm_chat) of
        undefined -> ok;
        _ -> [try swarm_chat:send(Part) catch exit:_ -> ok end || Part <- chunks(Report)],ok
    end.
chunks(Text) when byte_size(Text)=<?CHAT_LIMIT -> [Text];
chunks(Text) ->
    Cut=case binary:matches(binary:part(Text,0,?CHAT_LIMIT),<<"\n">>) of
        [] -> ?CHAT_LIMIT;
        Matches -> element(1,lists:last(Matches))+1
    end,
    <<Part:Cut/binary,Rest/binary>> = Text,
    [Part|chunks(Rest)].
