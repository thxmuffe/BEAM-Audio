%% Owner of the native synth (native/synth/synth.cpp), as ba_audio_engine owns
%% the engine. The synth makes the sound and sends it straight to the engine's
%% local input on this machine; no audio crosses here. The capture that
%% publishes it starts it linked, and it stops with that capture.
-module(ba_synth).
-behaviour(gen_server).
-export([start_link/1,executable/0,play/3,random_tones/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

%% EnginePort: the engine's local input (start_capture with source local).
start_link(EnginePort) -> gen_server:start_link(?MODULE,EnginePort,[]).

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

%% Built beside the engine (builds/CLI/ba_synth, .exe on Windows).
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
