%% Playing this Device's part of a calibration round: joining it, opening the
%% outputs, telling the others what will play, and keeping to its slots of the
%% plan. The round's process calls these functions: ba_calibration_playback,
%% which only plays, or a controller's, which also plans, records and analyses.
-module(ba_calibration_player).
-export([can_play/0,invited/2,join/3,decline/3,acquire/2,patience/1,forward/3]).
-export([invitation/3,sound/1,open/3,tell_entry/3,missing_hardware/2,slots/1,starts/2,schedule/6,play/5,switch/1,stop/1,close/1]).
-export([hush/1,publish/2,played/2,failed/3,notice/2,problem/2,event/3,brief/1,volume/0,volumes/1]).
-export([start_turns/3,turns/1]).
-ifdef(TEST).
-export([can_play/3,reach_mm/1,hush_ms/1,own_turns/3,default_turns/1]).
-endif.

%% A round's sound (signals.h): sweep, alone, or solfeggio, over the music. How
%% long each lasts, and how long after a slot starts the next one does. The
%% runs overlap; the start tells them apart. So a speaker may arrive only so
%% late: Bluetooth gets longer. A silent slot is for an iPhone to change speakers.
-define(LENGTH(Sound),case Sound of solfeggio -> 1000;sweep -> 4000 end).
%% The runs need less than the sweeps: other sound makes room for them (-7 dB).
-define(LEVEL(Sound),case Sound of solfeggio -> 0.45;sweep -> 1 end).
-define(NEXT,300).
-define(NEXT_BLUETOOTH,1500).
-define(NEXT_SWEEP,3500).
-define(WAIT,8000).
-define(TURN,2000).
-define(PLANNING,30000).
%% A Device whose own knob is lower than this warns that it may not be heard.
-define(LOW_VOLUME,10).

%% An Inspector plays nothing, and a null output only pretends to. The Linux
%% engine has no other output (adapters/Linux/adapter.cpp).
can_play() -> can_play(host(),application:get_env(ba_device,session_observer,false),swarm_settings:app(audio_output,device)).
%% Android is Linux to Erlang, but its engine has a real output (adapters/Android).
host() ->
    case swarm_settings:env("BA_PLATFORM")=:="android" andalso ba_audio_engine:available() of
        true -> android;
        false -> os:type()
    end.
can_play({unix,linux},_,_) -> false;
can_play(_,Observer,Output) -> not Observer andalso Output=/=null.

%% What the starter sends. No sound named: the sweep, which every build plays.
%% Builds before 2026-12-28 refuse the others. Apply false: a round that only measures.
invitation(Members,Sound,Apply) ->
    Invitation=case Sound of sweep -> #{<<"members">> => Members};solfeggio -> #{<<"members">> => Members,<<"sound">> => <<"solfeggio">>} end,
    case Apply of true -> Invitation;false -> Invitation#{<<"apply">> => false} end.

sound(#{<<"sound">> := <<"solfeggio">>}) -> solfeggio;
sound(_) -> sweep.

%% Another Device's round names this one.
invited(Author,Members) ->
    case swarm_session:published_status() of
        #{state := authorized,id := Self} when Author=/=Self ->
            case lists:member(Self,Members) andalso can_play() of true -> {ok,Self}; false -> no end;
        _ -> no
    end.

%% Starts Module's process for this round, once the permissions Role needs are given.
join(Module,Role,#{id := Id,self := Self,members := [Starter|_]}=S) ->
    From=case Starter of Self -> <<"local">>;_ -> Starter end,
    maybe
        ok ?= check(can_play(),<<"This Device has no speaker to calibrate.">>),
        ok ?= check(swarm_session_scope:whereis(ba_local_calibration)=:=undefined,<<"Calibration is already running.">>),
        ok ?= check(Role=/=skip,<<"Calibration is disabled.">>),
        ok ?= check([]=:=[R || K <- permissions(Role),{error,R} <- [swarm_requests:approve(K,From)]],
                    <<"Check calibration permissions in Notifications and Settings, then calibrate again.">>),
        {started,{ok,_}} ?= {started,ba_audio_sup:start_analysis(Id,Module,[S#{role => Role}])},
        ok
    else
        {started,_} -> {error,<<"Cannot start calibration.">>};
        Error -> Error
    end.
permissions(speaker) -> [calibrate_speaker];
permissions(measure) -> [calibrate_speaker,calibrate_microphone].

decline(Id,Self,Reason) ->
    count_out(Id),
    notice(Self,["is not taking part in a neighbour's calibration. ",Reason]).

%% The engine, watched by the round's process, with the permissions in use.
acquire(Self,Role) ->
    maybe
        true ?= lists:all(fun(K) -> element(1,ba_audio_policy:enter(K))=:=ok end,permissions(Role)),
        {ok,E} ?= ba_audio_engine:ensure(),
        monitor(process,E),
        notice(Self,<<"is preparing for Session calibration.">>),
        {ok,E}
    else
        _ -> {error,unavailable}
    end.

%% How long to wait for the plan of the member at this place in the group.
patience(Place) -> ?WAIT+?TURN*Place.

%% A record for the round running here, if any.
forward(Author,Id,Value) ->
    case swarm_session_scope:whereis(ba_local_calibration) of
        undefined -> ok;
        Pid -> Pid ! {round,Id,Author,Value},ok
    end.

%% speaker: the outputs only; measure: with the microphones. Never waits: the
%% format comes as the answer to this request. Other sound goes on under solfeggio.
open(E,Role,Sound) ->
    Op=case Role of speaker -> speaker_open; measure -> local_open end,
    ba_audio_engine:send_command(E,#{op => Op,all_outputs => true,over_music => Sound=:=solfeggio}).

%% What this Device tells the round: it is ready now, and what it will play.
%% No outputs: it does not take part.
entry(#{output_channels := N}=Format) ->
    {ok,Now}=swarm_clock:session_time(erlang:monotonic_time(nanosecond)),
    #{<<"ready_ms">> => Now div 1000000,<<"outputs">> => N,<<"onboard">> => maps:get(onboard,Format,(1 bsl N)-1),
      <<"switch">> => maps:get(switch_after,Format,0),<<"reach_mm">> => reach_mm(maps:get(device_type,Format,<<>>)),
      <<"bluetooth">> => maps:get(bluetooth,Format,0) band ((1 bsl N)-1)}.

tell_entry(Id,Self,Format) ->
    [problem(Self,[<<"Calibration skipped ">>,maps:get(name,Issue),<<": ">>,maps:get(error,Issue)])
     || Issue <- maps:get(skipped_devices,Format,[])],
    [problem(Self,io_lib:format("is taking part, but its own volume is only ~B%, so the others may not hear it. Turn it up and calibrate again.",[V]))
     || V <- lists:sublist(volumes(Format),1),is_integer(V),V<?LOW_VOLUME],
    Entry=entry(Format),
    publish(Id,Entry),
    Entry.

count_out(Id) -> publish(Id,entry(#{output_channels => 0})).
missing_hardware(Id,Self) ->
    count_out(Id),
    notice(Self,<<"skipped calibration because a microphone or speaker is missing.">>).

%% How far a Device's own speakers are from its microphone, at most (mm). A
%% laptop's sit either side of the keyboard; an all-in-one's are below the
%% screen, with the microphone above it.
reach_mm(<<"phone">>) -> 80;
reach_mm(<<"tablet">>) -> 150;
reach_mm(<<"laptop">>) -> 200;
reach_mm(<<"desktop">>) -> 300;
reach_mm(<<"all_in_one">>) -> 350;
reach_mm(_) -> 150.

%% Every slot of the plan: {Device, output}, output 0 for a silent slot.
slots(Stack) ->
    lists:append([[{D,C} || C <- lists:seq(1,W)]++[{D,0} || W>0]++[{D,C} || C <- lists:seq(W+1,K)] || [D,K,_,W|_] <- Stack]).
%% The first half of a solfeggio round rises and the rest falls. The two would
%% hide each other, so the first to fall waits for the last to rise.
falls_from(Stack) -> (length(slots(Stack))+1) div 2.
%% When each slot starts, in ms after the first, and when the last one ends.
starts(sweep,Stack) -> lists:seq(0,length(slots(Stack))*?NEXT_SWEEP,?NEXT_SWEEP);
starts(solfeggio,Stack) ->
    Lengths=lists:append([[case C of
        0 -> ?NEXT_SWEEP;
        _ when Bluetooth band (1 bsl (C-1))=/=0 -> ?NEXT_BLUETOOTH;
        _ -> ?NEXT
    end || {_,C} <- slots([Entry])] || [_,_,_,_,_|Rest]=Entry <- Stack,Bluetooth <- [case Rest of [B] -> B;[] -> 0 end]]),
    {Up,Down}=lists:split(falls_from(Stack)-1,Lengths),
    lists:reverse(lists:foldl(fun(Ms,[At|_]=Starts) -> [At+Ms|Starts] end,[0],Up++[max(hd(Down),?NEXT_BLUETOOTH)|tl(Down)])).

%% Timed turns while the programme goes on, so that a microphone can tell the
%% speakers apart: each names a member, when it begins after the round's start,
%% how long it lasts, how much quieter (cdB) and later (us) the programme then
%% plays, and a test sound to add: a sweep from F1 to F2 Hz, or with F1 0 noise
%% seeded by F2, at a level in cdB. Whoever starts them records and analyses.
-define(TURNS_LEAD_MS,3000).
-define(QUIET,-8000).
%% Turns: maps with device (a member's ID or its start), at_ms, ms and any of
%% db, delay_ms, f1, f2 and level_db; [] gives default_turns/1.
start_turns(Self,Peers,Turns) ->
    Members=lists:sublist([Self|Peers--[Self]],8),
    try [wire(T,Members) || T <- case Turns of [] -> default_turns(Members);_ -> Turns end] of
        Wired ->
            {ok,Now}=swarm_clock:session_time(erlang:monotonic_time(nanosecond)),
            Start=Now div 1000000+?TURNS_LEAD_MS,
            Id=swarm_hex:random(16),
            V=#{<<"for">> => Members,<<"start_ms">> => Start,<<"turns">> => Wired},
            {calibration,_,_,Valid}=ba_calibration_records:gossip_topic(<<"calibrate:",Id/binary>>),
            ok=Valid(V),
            publish(Id,V),
            turns(V),
            {ok,#{round => Id,start_ms => Start,members => Members,turns => Wired}}
    catch
        error:_ -> {error,<<"A turn needs device (a member), at_ms and ms; at most 32 turns.">>}
    end.
%% Each member in order plays 6 dB quieter for 3 s, every 5 s.
default_turns(Members) ->
    [#{<<"device">> => M,<<"at_ms">> => I*5000,<<"ms">> => 3000,<<"db">> => -6}
     || {I,M} <- lists:enumerate(0,Members)].
wire(#{<<"device">> := Prefix,<<"at_ms">> := At,<<"ms">> := Ms}=T,Members) ->
    [Index]=[I || {I,M} <- lists:enumerate(0,Members),string:prefix(M,Prefix)=/=nomatch],
    N=fun(Key,Default,Scale) -> round(maps:get(Key,T,Default)*Scale) end,
    [Index,At,Ms,N(<<"db">>,0,100),N(<<"delay_ms">>,0,1000),N(<<"f1">>,0,1),N(<<"f2">>,0,1),
     max(?QUIET,N(<<"level_db">>,-80,100))].

%% This Device's turns, if it takes part in calibration and is playing.
turns(#{<<"for">> := Members,<<"start_ms">> := Start,<<"turns">> := Turns}) ->
    maybe
        #{state := authorized,id := Self} ?= swarm_session:published_status(),
        [_|_]=Own ?= own_turns(Self,Members,Turns),
        true ?= ba_audio_policy:calibration_role()=/=skip,
        Engine=swarm_session_scope:whereis(ba_audio_engine),
        true ?= is_pid(Engine),
        gen_server:cast(Engine,{turns,[#{start_ns => (Start+At)*1000000,ms => Ms,db => Db/100,delay_us => Delay,
                                         f1 => F1,f2 => F2,level_db => Level/100}
                                       || [_,At,Ms,Db,Delay,F1,F2,Level] <- Own]})
    else
        _ -> ok
    end.
own_turns(Self,Members,Turns) ->
    [T || [I|_]=T <- Turns,lists:nth(I+1,Members)=:=Self].

%% This Device's turn in the plan, by its audio clock. N: its outputs now.
%% Answers: the entries heard, which tell whose clock set a wrong start.
schedule(E,Sound,Self,#{<<"start_ms">> := Start,<<"stack">> := Stack},N,Answers) ->
    Slots=slots(Stack),
    maybe
        [{K,W}] ?= [{C,X} || [D,C,_,X|_] <- Stack,D=:=Self],
        ok ?= check(K=<N,io_lib:format("The plan has ~B outputs for this Device, but its audio device now has ~B.",[K,N])),
        {ok,#{internal_ns := Host,session_ns := Now}} ?= ba_audio_engine:command(E,#{op => clock}),
        ok ?= check(is_integer(Now),"The audio clock has no Session time yet."),
        {ok,Mine} ?= swarm_clock:session_time(erlang:monotonic_time(nanosecond)),
        ok ?= audio_clock(E,Now-Mine),
        Remaining=Start-Now div 1000000,
        ok ?= check(Remaining>300 andalso Remaining=<5000,
                    [io_lib:format("The round starts in ~B ms by this Device's clock; it must be 300 to 5000 ms away.",[Remaining]),
                     ahead(Answers,Mine div 1000000)]),
        {ok,#{sound => Sound,starts => starts(Sound,Stack),falls_from => falls_from(Stack),first_host_ns => Host+Start*1000000-Now,remaining => Remaining,
              offset => length(lists:takewhile(fun({D,_}) -> D=/=Self end,Slots)),channels => K,switch_after => W}}
    else
        [] -> {error,<<"The round started without this Device, which answered too late.">>};
        {ok,_} -> {error,<<"The audio clock gave no reading.">>};
        {error,Reason} -> {error,Reason};
        _ -> {error,<<"Output count changed.">>}
    end.

%% The volume a round plays at: the Session's (ba_session_volume).
volume() -> case ba_session_volume:current() of none -> 100;V -> V end.
%% The volume the starter named for this round, or as this Device knows it.
volume(Id,Starter) ->
    case swarm_gossip:newest(Starter,<<"calibration_volume">>) of
        #{value := #{<<"round">> := Id,<<"volume">> := V}} -> V;
        _ -> volume()
    end.
%% The system volume of each output channel, in percent; null when unknown.
volumes(Format) ->
    lists:append([lists:duplicate(N,case V>=0 of true -> round(V*100); false -> null end)
                  || #{channels := N,volume := V} <- maps:get(outputs,Format,[])]).

%% Plays the turn. The caller gets switch when the outputs should change and
%% stop when the whole round is over. Path: where microphones, if open, record.
play(E,#{sound := Sound,starts := Starts,falls_from := Falls,first_host_ns := First,remaining := Remaining,offset := Offset,channels := K,switch_after := W},Id,Starter,Path) ->
    Volume=volume(Id,Starter),
    Backwards=case Sound of solfeggio -> #{falls_from => Falls};sweep -> #{} end,
    Play=Backwards#{op => local_play,path => unicode:characters_to_binary(Path),
           first_host_ns => First,starts_ms => Starts,own_slot => Offset,
           channels => K,%% Squared, like a stream's.
           switch_after => W,gain => ?LEVEL(Sound)*Volume*Volume/10000},
    case ba_audio_engine:command(E,Play) of
        {ok,_} ->
            %% The last slot's analysis window ends the sound's length after the slot.
            erlang:send_after(Remaining+lists:last(Starts)+?LENGTH(Sound)+500,self(),stop),
            %% Its own speaker 1.5 s into the silent slot: 1 s or more after the last
            %% Bluetooth sound, which may play late, and 2 s before the next.
            [erlang:send_after(Remaining+lists:nth(Offset+W+1,Starts)+1500,self(),switch) || W>0],
            ba_stream_history:event(calibration_volume,played,#{round => Id,volume_pct => Volume}),
            ok;
        Error -> Error
    end.

switch(E) -> ba_audio_engine:command(E,#{op => local_switch}).
stop(E) -> ba_audio_engine:command(E,#{op => local_stop}).
%% As the round's process ends: a state without engine has nothing open.
close(#{engine := E}) -> try ba_audio_engine:command(E,#{op => local_stop},3000) catch exit:_ -> ok end;
close(_) -> ok.

%% Sweeps need a quiet room, so a Device that hears of such a round is silent
%% until it ends, also when it takes no part or fails. First for as long as the
%% members may take to agree on the plan, then through the plan.
hush(Value) ->
    case {hush_ms(Value),swarm_session_scope:whereis(ba_audio_engine)} of
        {{Ms,Extend},E} when is_pid(E) -> gen_server:cast(E,{hush,Ms,Extend});
        _ -> ok
    end.
hush_ms(#{<<"members">> := _}=Invitation) -> case sound(Invitation) of sweep -> {?PLANNING,false};solfeggio -> none end;
hush_ms(#{<<"start_ms">> := Start,<<"stack">> := Stack}) ->
    case swarm_clock:session_time(erlang:monotonic_time(nanosecond)) of
        {ok,Now} -> {max(0,Start-Now div 1000000+lists:last(starts(sweep,Stack))+?LENGTH(sweep)),true};
        _ -> none
    end;
hush_ms(_) -> none.

publish(Id,Value) -> hush(Value),swarm_gossip:promise(<<"calibrate:",Id/binary>>,Value).
%% The end of a round without recording: an empty result.
played(Id,Self) ->
    publish(Id,#{<<"detected">> => 0,<<"total">> => 0,<<"clipped">> => 0,<<"arrivals">> => []}),
    notice(Self,<<"finished speaker-only calibration.">>).
%% Neighbours see the reason too, as they see results.
failed(Id,Self,Reason) ->
    Text=case is_binary(Reason) of true -> Reason;false -> <<"Audio unavailable.">> end,
    problem(Self,["Calibration failed. ",Text]),
    event(failed,Id,#{error => brief(Text)}),
    publish(Id,#{<<"failed">> => unicode:characters_to_binary(string:slice(Text,0,160))}).
%% Progress is for whoever debugs a round.
notice(Self,Text) -> swarm_chat:notice(calibration,Self,iolist_to_binary(Text),debug).
problem(Self,Text) ->
    swarm_chat:notice(calibration,Self,iolist_to_binary(Text),ba_session_alignment:problem_level()).
%% For the report: the history keeps texts of up to 64 bytes.
event(What,Id,Details) -> ba_stream_history:event(calibration,What,Details#{round => Id}).
brief(Text) when is_binary(Text),byte_size(Text)=<64 -> Text;
brief(Text) when is_binary(Text) ->
    Short=string:slice(Text,0,60),
    case byte_size(Short)=<64 of true -> Short;false -> string:slice(Text,0,16) end;
brief(_) -> <<"unknown">>.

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
