%% Owner of the native synth (native/synth/synth.cpp), as ba_audio_engine owns
%% the engine. The synth makes the sound and sends it straight to the engine's
%% local input on this machine; no audio crosses here. The capture that
%% publishes it starts it linked, and it stops with that capture.
-module(ba_synth).
-behaviour(gen_server).
-export([start_link/1,executable/0,play/2,random_tones/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

%% EnginePort: the engine's local input (start_capture with source local).
start_link(EnginePort) -> gen_server:start_link(?MODULE,EnginePort,[]).

%% Plays [{Hz,Ms}] once in place of what it plays now, then silence.
play(Synth,Tones) -> gen_server:call(Synth,{play,Tones}).

%% A 3 s test sequence: tones of 200-800 ms in 10 ms steps, 500-3000 Hz in
%% 100 Hz steps, no two neighbours alike.
random_tones() -> random_tones(3000,0).
random_tones(Left,Previous) ->
    Ms=case Left>800 of true -> 10*rand:uniform(min(80,(Left-200) div 10)-20+1)+190;false -> Left end,
    Choices=[F || F <- lists:seq(500,3000,100),F=/=Previous],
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

handle_call({play,Tones},_,#{port := Port}=S) ->
    true=port_command(Port,["tones",[io_lib:format(" ~b:~b",[Hz,Ms]) || {Hz,Ms} <- Tones],"\n"]),
    {reply,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({Port,{exit_status,Status}},#{port := Port}=S) -> {stop,{synth_exited,Status},S};
handle_info(_,S) -> {noreply,S}.
