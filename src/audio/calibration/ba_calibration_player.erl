%% Playing this Device's sweeps in a calibration round: opening the outputs,
%% telling the others what will play, and keeping to its slots of the plan.
%% Who takes part, the plan and what the microphones heard belong to the round
%% (ba_session_calibration), whose process calls these functions.
-module(ba_calibration_player).
-export([open/2,entry/1,slots/1,schedule/5,play/4,switch/1,stop/1,stride/0,volume/0,gain/1,can_play/0]).
-ifdef(TEST).
-export([can_play/3]).
-endif.

-define(STRIDE,3500).
-define(SWEEP,4000).

%% An Inspector plays nothing, and a null output only pretends to. The Linux
%% engine has no other output (platforms/Linux/engine_shell.cpp).
can_play() -> can_play(os:type(),application:get_env(ba_device,session_observer,false),ba_settings:app(audio_output,device)).
can_play({unix,linux},_,_) -> false;
can_play(_,Observer,Output) -> not Observer andalso Output=/=null.

%% speaker: the outputs only; measure: with the microphones. Never waits: the
%% format comes as the answer to this request.
open(E,Role) ->
    Op=case Role of speaker -> speaker_open; measure -> local_open end,
    ba_audio_engine:send_command(E,#{op => Op,all_outputs => true}).

%% What this Device tells the round: it is ready now, and what it will play.
%% Reach: how far its own speakers are from its microphone, at most (mm).
%% No outputs: it does not take part.
entry(#{output_channels := N}=Format) ->
    {ok,Now}=ba_clock:session_time(erlang:monotonic_time(nanosecond)),
    #{<<"ready_ms">> => Now div 1000000,<<"outputs">> => N,<<"onboard">> => maps:get(onboard,Format,(1 bsl N)-1),
      <<"switch">> => maps:get(switch_after,Format,0),<<"reach_mm">> => maps:get(reach_mm,Format,150),
      <<"bluetooth">> => maps:get(bluetooth,Format,0) band ((1 bsl N)-1)}.

%% Every slot of the plan: {Device, output}, output 0 for a silent slot.
slots(Stack) ->
    lists:append([[{D,C} || C <- lists:seq(1,W)]++[{D,0} || W>0]++[{D,C} || C <- lists:seq(W+1,K)] || [D,K,_,W|_] <- Stack]).
%% From one slot's start to the next (ms).
stride() -> ?STRIDE.

%% This Device's turn in the plan, by its audio clock. N: its outputs now.
%% Answers: the entries heard, which tell whose clock set a wrong start.
schedule(E,Self,#{<<"start_ms">> := Start,<<"stack">> := Stack},N,Answers) ->
    Slots=slots(Stack),
    maybe
        [{K,W}] ?= [{C,X} || [D,C,_,X|_] <- Stack,D=:=Self],
        ok ?= check(K=<N,io_lib:format("The plan has ~B outputs for this Device, but its audio device now has ~B.",[K,N])),
        {ok,#{internal_ns := Host,session_ns := Now}} ?= ba_audio_engine:command(E,#{op => clock}),
        ok ?= check(is_integer(Now),"The audio clock has no Session time yet."),
        {ok,Mine} ?= ba_clock:session_time(erlang:monotonic_time(nanosecond)),
        ok ?= audio_clock(E,Now-Mine),
        Remaining=Start-Now div 1000000,
        ok ?= check(Remaining>300 andalso Remaining=<5000,
                    [io_lib:format("The round starts in ~B ms by this Device's clock; it must be 300 to 5000 ms away.",[Remaining]),
                     ahead(Answers,Mine div 1000000)]),
        {ok,#{count => length(Slots),first_host_ns => Host+Start*1000000-Now,remaining => Remaining,
              offset => length(lists:takewhile(fun({D,_}) -> D=/=Self end,Slots)),channels => K,switch_after => W}}
    else
        [] -> {error,<<"The round started without this Device, which answered too late.">>};
        {ok,_} -> {error,<<"The audio clock gave no reading.">>};
        {error,Reason} -> {error,Reason};
        _ -> {error,<<"Output count changed.">>}
    end.

%% The volume of a round's sweeps: the Session's (ba_session_volume). With
%% nobody on air: full, so each Device's own knob alone sets it.
volume() -> case ba_session_volume:current() of none -> 100;{_,V} -> V end.
%% The sweeps' gain at this volume, like a stream's: a knob position, squared.
%% A Device that plays through the knob that set it is turned down already.
gain(V) ->
    case ba_session_volume:current() of
        none -> V*V/10000;
        {Author,_} -> case ba_session_volume:own_knob(Author) of true -> 1.0;false -> V*V/10000 end
    end.

%% Plays the turn. The caller gets switch when the outputs should change and
%% stop when the whole round is over. Path: where microphones, if open, record.
play(E,#{count := Count,first_host_ns := First,remaining := Remaining,offset := Offset,channels := K,switch_after := W},Gain,Path) ->
    Play=#{op => local_play,path => unicode:characters_to_binary(Path),ms => ?SWEEP,
           first_host_ns => First,count => Count,start_host_ns => First+Offset*?STRIDE*1000000,stride_ms => ?STRIDE,
           channels => K,switch_after => W,gain => Gain},
    case ba_audio_engine:command(E,Play) of
        {ok,_} ->
            %% The last slot's analysis window ends 1.2 s after its sweep.
            erlang:send_after(Remaining+(Count-1)*?STRIDE+?SWEEP+1500,self(),stop),
            %% Its own speaker 1.5 s into the silent slot: 1 s after the
            %% last Bluetooth sweep, which may play late, and 2 s before the next.
            [erlang:send_after(Remaining+(Offset+W)*?STRIDE+1500,self(),switch) || W>0],
            ok;
        Error -> Error
    end.

switch(E) -> ba_audio_engine:command(E,#{op => local_switch}).
stop(E) -> ba_audio_engine:command(E,#{op => local_stop}).

%% The engine's Session time must agree with this Device's own; after the host
%% clock stopped (the Mac slept) it lags. Re-align it now and say so.
audio_clock(_,Off) when abs(Off)=<250000000 -> ok;
audio_clock(E,Off) ->
    gen_server:cast(E,{clock_synced,1000}),
    {error,iolist_to_binary(io_lib:format(
        "This Device's audio clock is ~.1f s ~s its Session clock, as after the computer slept. "
        "It is re-aligning now; start the round again.",[abs(Off)/1.0e9,case Off<0 of true -> "behind";false -> "ahead of" end]))}.
%% The member whose ready time is furthest ahead of this Device's clock set the start.
ahead(Stack,MineMs) ->
    case lists:sort([{T,D} || D := #{<<"ready_ms">> := T} <- Stack]) of
        [] -> [];
        Sorted ->
            {T,D}=lists:last(Sorted),
            case T-MineMs of
                Ms when Ms>1000 -> io_lib:format(" Device ~s's clock reads ~.1f s ahead of this Device's.",[binary:part(D,0,min(12,byte_size(D))),Ms/1000]);
                _ -> []
            end
    end.

check(true,_) -> ok;
check(false,Why) -> {error,iolist_to_binary(Why)}.
