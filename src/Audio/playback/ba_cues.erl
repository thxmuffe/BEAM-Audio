%% Things neighbouring Devices play together over the programme, each part
%% timed on the shared clock: building blocks for any app on BEAM Audio. One
%% Device sends a record; each Device it names (at most eight) plays its own
%% part. Calibration methods and effects are built from these.
%%
%% A gossip record holds at most about a kilobyte, so it is packed: "for" has the
%% first 8 bytes of each member's ID, the sender's first, and rows are binaries.
%%
%% turns/3: Devices take turns playing quieter, later or with a test sound.
%% moving_sound/6: bell notes that move along a path between the speakers.
-module(ba_cues).
-export([turns/3,moving_sound/6,heard/2]).
-ifdef(TEST).
-export([own_turns/2,default_turns/1,chime_gains/3,prefix/1,turn/2,speaker/2]).
-endif.

%% Timed turns while the programme goes on, so that a microphone can tell the
%% speakers apart: each names a member, when it begins after the round's start,
%% how long it lasts, how much quieter (cdB) and later (us) the programme then
%% plays, and a test sound to add: a sweep from F1 to F2 Hz, or with F1 0 noise
%% seeded by F2, at a level in cdB. Whoever starts them records and analyses.
-define(TURNS_LEAD_MS,3000).
-define(QUIET,-8000).
%% Turns: maps with device (a member's ID or its start), at_ms, ms and any of
%% db, delay_ms, f1, f2 and level_db; [] gives default_turns/1.
turns(Self,Peers,Turns) ->
    Members=lists:sublist([Self|Peers--[Self]],8),
    try [wire(T,Members) || T <- case Turns of [] -> default_turns(Members);_ -> Turns end] of
        Wired ->
            {Id,Start}=send(?TURNS_LEAD_MS,Members,#{<<"turns">> => << <<(turn(I,Values))/binary>> || [I|Values] <- Wired >>}),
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

turn(I,[At,Ms,Db,Delay,F1,F2,Level]) -> <<I,At:24,Ms:16,Db:16/signed,Delay:24,F1:16,F2:16,Level:16/signed>>.
speaker(I,[C,X,Y,Z]) -> <<I,C,X:16/signed,Y:16/signed,Z:16/signed>>.
prefix(Id) -> binary:part(binary:decode_hex(Id),0,8).

%% A record from Author: this Device's part, if it is named and takes part.
heard(Author,#{<<"for">> := <<First:8/binary,_/binary>>}=V) ->
    case prefix(Author)=:=First of true -> play(V);false -> ok end.
play(#{<<"for">> := Members,<<"start_ms">> := Start}=V) ->
    ba_sounds:planned(sounds([binary:encode_hex(M) || <<M:8/binary>> <= Members],Start,V)),
    maybe
        #{state := authorized,id := Self} ?= swarm_session:published_status(),
        {_,Index} ?= lists:keyfind(prefix(Self),1,lists:zip([M || <<M:8/binary>> <= Members],lists:seq(0,byte_size(Members) div 8-1))),
        Engine=swarm_session_scope:whereis(ba_audio_engine),
        true ?= ba_audio_policy:calibration_role()=/=skip andalso is_pid(Engine),
        part(Engine,Index,Start,V)
    else
        _ -> ok
    end.
%% Every member's part, as a view shows it.
sounds(Members,Start,#{<<"turns">> := Turns}) ->
    [#{device => lists:nth(I+1,Members),channel => 0,at => Start+At,ms => Ms,f1 => F1,f2 => case F1 of 0 -> 0;_ -> F2 end,level => 1.0}
     || <<I,At:24,Ms:16,_:16,_:24,F1:16,F2:16,Level:16/signed>> <= Turns,Level> -8000];
sounds(Members,Start,#{<<"ms">> := Ms,<<"path">> := Path,<<"notes">> := Notes,<<"speakers">> := Speakers}) ->
    Rows=[[I,C,X,Y,Z] || <<I,C,X:16/signed,Y:16/signed,Z:16/signed>> <= Speakers],
    Points=[[X,Y,Z] || <<X:16/signed,Y:16/signed,Z:16/signed>> <= Path],
    [#{device => lists:nth(I+1,Members),channel => C,at => Start+At,ms => 180,f1 => Hz,f2 => Hz,level => Level}
     || [I,C|_] <- Rows,{Left,Right} <- [chime_gains(I,Rows,Points)],<<At:16,Hz:16>> <= Notes,
        Level <- [lists:nth(1+round(At/Ms*(length(Points)-1)),case C of 1 -> Left;2 -> Right end)],Level>0.25].
part(Engine,Index,Start,#{<<"turns">> := Turns}) ->
    case own_turns(Index,Turns) of
        [] -> ok;
        Own -> gen_server:cast(Engine,{turns,[#{start_ns => (Start+At)*1000000,ms => Ms,db => Db/100,delay_us => Delay,
                                              f1 => F1,f2 => F2,level_db => Level/100}
                                            || [At,Ms,Db,Delay,F1,F2,Level] <- Own]})
    end;
part(Engine,Index,Start,#{<<"ms">> := Ms,<<"path">> := Path,<<"notes">> := Notes,<<"speakers">> := Speakers}) ->
    Rows=[[I,C,X,Y,Z] || <<I,C,X:16/signed,Y:16/signed,Z:16/signed>> <= Speakers],
    case chime_gains(Index,Rows,[[X,Y,Z] || <<X:16/signed,Y:16/signed,Z:16/signed>> <= Path]) of
        none -> ok;
        {Left,Right} -> gen_server:cast(Engine,{chime,Start*1000000,Ms,Left,Right,[[At,Hz] || <<At:16,Hz:16>> <= Notes]})
    end.
own_turns(Index,Turns) ->
    [[At,Ms,Db,Delay,F1,F2,Level]
     || <<I,At:24,Ms:16,Db:16/signed,Delay:24,F1:16,F2:16,Level:16/signed>> <= Turns,I=:=Index].

%% A sound that moves through the room: its places over time (Path), and where
%% the members' speakers are, both as [X,Y,Z] in cm. Each Device works out from
%% them how loud each of its own two channels is along the way.
-define(CHIME_LEAD_MS,2000).
%% Speakers: maps with device, channel and position in metres. Path: positions
%% in metres, evenly spaced over Ms. Notes: [at ms, Hz] of its bells.
moving_sound(Self,Peers,Speakers,Path,Notes,Ms) ->
    Members=lists:sublist([Self|Peers--[Self]],8),
    Cm=fun(P) -> [max(-32000,min(32000,round(X*100))) || X <- P] end,
    try
        Rows=lists:sublist([[I,C|Cm(P)] || #{<<"device">> := D,<<"channel">> := C,<<"position">> := P} <- Speakers,
                               (C=:=1 orelse C=:=2),{I,M} <- lists:enumerate(0,Members),M=:=D],16),
        {_,Start}=send(?CHIME_LEAD_MS,Members,#{<<"ms">> => Ms,
            <<"path">> => << <<X:16/signed,Y:16/signed,Z:16/signed>> || P <- Path,[X,Y,Z] <- [Cm(P)] >>,
            <<"notes">> => << <<At:16,Hz:16>> || [At,Hz] <- Notes >>,
            <<"speakers">> => << <<(speaker(I,Row))/binary>> || [I|Row] <- Rows >>}),
        {ok,#{start_ms => Start,ms => Ms,speakers => length(Rows)}}
    catch
        error:_ -> {error,<<"A sound needs speakers (device, channel, position), a path of 2 to 48 positions, 1 to 64 notes and 1 to 30 s.">>}
    end.
%% Along the path, each channel's share of all the speakers' loudness, which
%% falls with distance: the total stays even wherever the sound is.
chime_gains(Index,Speakers,Path) ->
    Own=[{C,[X,Y,Z]} || [I,C,X,Y,Z] <- Speakers,I=:=Index],
    Near=fun(At,[X,Y,Z]) -> [Px,Py,Pz]=At,1/math:sqrt(((X-Px)*(X-Px)+(Y-Py)*(Y-Py)+(Z-Pz)*(Z-Pz))/10000+0.25) end,
    Gain=fun(Channel) ->
        Positions=case [P || {C,P} <- Own,C=:=Channel] of [] -> [P || {_,P} <- Own];Mine -> Mine end,
        [begin
             All=math:sqrt(lists:sum([V*V || [_,_,X,Y,Z] <- Speakers,V <- [Near(At,[X,Y,Z])]])),
             lists:max([Near(At,P) || P <- Positions])/All
         end || At <- Path]
    end,
    case Own of [] -> none;_ -> {Gain(1),Gain(2)} end.

%% The record goes to the Devices it names; this one plays its part at once.
send(Lead,Members,Record) ->
    {ok,Now}=swarm_clock:session_time(erlang:monotonic_time(nanosecond)),
    Start=Now div 1000000+Lead,
    V=Record#{<<"for">> => << <<(prefix(M))/binary>> || M <- Members >>,<<"start_ms">> => Start},
    Id=swarm_hex:random(16),
    {calibration,_,_,Valid}=ba_calibration_records:gossip_topic(<<"calibrate:",Id/binary>>),
    ok=Valid(V),
    swarm_gossip:promise(<<"calibrate:",Id/binary>>,V),
    play(V),
    {Id,Start}.
