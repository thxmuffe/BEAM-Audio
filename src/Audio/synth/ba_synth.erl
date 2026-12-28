%% Owner of the native synth (src/Audio/native/synth/synth.cpp), as ba_audio_engine owns
%% the engine. The synth makes the sound and sends it straight to the engine's
%% local input on this machine; no audio crosses here. The capture that
%% publishes it starts it linked, and it stops with that capture.
-module(ba_synth).
-behaviour(gen_server).
-export([start_link/1,start_for/1,executable/0,play/3,play_at/4,random_tones/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

%% EnginePort: the engine's local input (start_capture with source local).
start_link(EnginePort) -> gen_server:start_link(?MODULE,EnginePort,[]).

%% For a capture the engine has started: a local input (its reply names a
%% port) is fed by a synth linked to the caller, #{synth => Pid}; any other
%% input needs none, #{}; error when the synth could not start.
start_for(#{port := Port}) -> case start_link(Port) of {ok,Synth} -> #{synth => Synth};_ -> error end;
start_for(_) -> #{}.

%% Play Signal at a Session time: {session_ns,N}, or {in_ms,Ms} from now.
%% The synth shares the engine's host clock: the engine's reading of both
%% clocks at one instant turns Session time into host time. {ok,AtSessionNs}.
play_at(Synth,Engine,Start,Signal) ->
    case ba_audio_engine:command(Engine,#{op => clock}) of
        {ok,#{internal_ns := Host,session_ns := Now}} when is_integer(Now) ->
            At=case Start of {session_ns,N} -> N;{in_ms,Ms} -> Now+Ms*1000000 end,
            case At-Now >= 50000000 of
                true -> ok=play(Synth,Host+(At-Now),Signal),{ok,At};
                false -> {error,<<"The start is less than 50 ms away.">>}
            end;
        _ -> {error,<<"The clock is not ready.">>}
    end.

%% Silences what it plays now; plays Signal once from HostNs (the engine's host
%% clock: ba_audio_capture converts Session time), then silence. Signal:
%% {tones,[{Hz,Ms}]} or {sweep,F1,F2,Ms} (an exponential sine sweep).
play(Synth,HostNs,Signal) -> gen_server:call(Synth,{play,HostNs,Signal}).

%% A test sequence TotalMs long (at least the shortest tone): tones of 30-80 ms
%% in 10 ms steps, 100-10000 Hz in 100 Hz steps, no two neighbours alike;
%% about 70 frequencies in 4 s.
-define(SHORTEST,30).
-define(LONGEST,80).
random_tones(TotalMs) -> random_tones(TotalMs,0).
random_tones(Left,Previous) ->
    %% The last tone takes what is left; no remainder is ever shorter than the shortest.
    Ms=case Left>?LONGEST of
        true -> Hi=min(?LONGEST,Left-?SHORTEST),?SHORTEST+10*(rand:uniform((Hi-?SHORTEST) div 10+1)-1);
        false -> Left
    end,
    Choices=[F || F <- lists:seq(100,10000,100),F=/=Previous],
    Hz=lists:nth(rand:uniform(length(Choices)),Choices),
    [{Hz,Ms}|case Left-Ms of 0 -> [];Rest -> random_tones(Rest,Hz) end].

%% Built beside the engine (builds/Audio/ba_synth, .exe on Windows).
executable() ->
    Engine=ba_audio_engine:executable(),
    filename:join(filename:dirname(Engine),"ba_synth"++filename:extension(Engine)).

%% The port is linked: when this process ends, the synth's stdin closes and it exits.
init(EnginePort) ->
    {ok,#{port => open_port({spawn_executable,executable()},
        [{args,["--port",integer_to_list(EnginePort)]},exit_status,binary,hide])}}.

handle_call({play,HostNs,Signal},_,#{port := Port}=S) ->
    Line=case Signal of
        {tones,Tones} -> ["tones ",integer_to_list(HostNs),[io_lib:format(" ~b:~b",[Hz,Ms]) || {Hz,Ms} <- Tones]];
        {sweep,F1,F2,Ms} -> io_lib:format("sweep ~b ~b ~b ~b",[HostNs,F1,F2,Ms])
    end,
    true=port_command(Port,[Line,"\n"]),
    {reply,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({Port,{exit_status,Status}},#{port := Port}=S) -> {stop,{synth_exited,Status},S};
handle_info(_,S) -> {noreply,S}.
