%% What Devices tell each other about calibration: the topics, what a record may
%% hold, and who gets it. A Device rejects a record on a topic it does not know
%% and does not pass it on, so these formats stay the same between builds.
-module(ba_calibration_records).
-behaviour(swarm_gossip_owners).
-export([gossip_topic/1,gossip_event/1,valid_placement/2,arrivals/1]).

%% Its gossip record (swarm_gossip_owners): one round's announcements, one hop,
%% short-lived; a round belongs to one neighbour group.
gossip_topic(<<"calibrate:",Id/binary>>) ->
    true=swarm_hex:valid(Id,32),
    {calibration,neighbour_once,6000,fun valid_record/1};
%% A Device with a speaker says so once. One without says nothing about
%% calibration at all, and no starter waits for it.
%% A job's round, told to neighbours outside it so that they are silent for it.
gossip_topic(<<"quiet:",Id/binary>>) ->
    true=swarm_hex:valid(Id,32),
    {calibration_quiet,neighbour_once,6000,fun(#{<<"members">> := _}=V) -> valid_record(V);
                                             (#{<<"start_ms">> := _}=V) -> valid_record(V) end};
gossip_topic(<<"calibrates">>) -> {calibrates,promise,infinity,fun(true) -> ok end};
%% What a member of a round heard, for that round's group only: <<"group">> is the
%% round's ID.
gossip_topic(<<"spatial">>) -> {spatial,group_promise,infinity,fun valid/1};
gossip_topic(<<"loudness">>) -> {loudness,group_promise,infinity,fun valid_loudness/1};
%% The volume of a round's sounds, from its starter (ba_calibration_player).
%% It also tells the whole Session that a round began. Builds before 2026-12-25
%% move their volume knob to it.
gossip_topic(<<"calibration_volume">>) -> {calibration_volume,promise,3600000,fun valid_volume/1};
%% Where a Device's speakers were put by hand, for its neighbours, and an edit of
%% them sent to the Device they belong to.
gossip_topic(<<"speaker_places">>) -> {speaker_places,neighbour_promise,infinity,fun valid_places/1};
gossip_topic(<<"place_speakers">>) -> {place_speakers,command,10000,fun valid_places/1};
%% A timing offset typed in for another Device's speaker, sent to that Device.
gossip_topic(<<"set_offset">>) -> {set_offset,command,10000,fun valid_offset/1};
%% A round's delays from its starter to one member, and that member's answer.
gossip_topic(<<"round_offsets">>) -> {round_offsets,command,10000,fun valid_values/1};
gossip_topic(<<"round_applied">>) -> {round_applied,command,10000,fun valid_applied/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{topic := <<"quiet:",_/binary>>,value := V}}) -> ba_calibration_player:hush(V);
%% A round run for a job says its records there, and plays in the parent Session.
gossip_event({delivered,#{author := A,topic := <<"calibrate:",Id/binary>>,value := V}}) ->
    case swarm_jobs:info(swarm_scope:current()) of
        #{parent := Parent} -> swarm_scope:run(Parent,fun() -> ba_calibration:event({record,A,Id,V}) end);
        none -> ba_calibration:event({record,A,Id,V})
    end;
gossip_event({delivered,#{topic := <<"loudness">>,value := #{<<"group">> := Id}}}) ->
    ba_calibration:event({loudness,Id});
gossip_event({delivered,#{author := A,topic := <<"calibration_volume">>,value := #{<<"round">> := Id},revision := At}}) ->
    case swarm_membership:published_status() of
        #{id := A} -> ok;
        _ -> ba_calibration:event({began,Id,At})
    end;
%% The retained model is read from gossip by round. Replaying a saved
%% placement never starts a sound or changes an existing alignment.
gossip_event({delivered,#{author := A,subject := Device,topic := <<"place_speakers">>,value := V}}) ->
    case swarm_membership:published_status() of
        #{id := Device} -> ba_calibration:event({move,A,V});
        _ -> ok
    end;
gossip_event({delivered,#{author := A,subject := Device,topic := <<"set_offset">>,value := V}}) ->
    case swarm_membership:published_status() of
        #{id := Device} -> ba_calibration:event({offset,A,V});
        _ -> ok
    end;
gossip_event({delivered,#{author := A,subject := Device,topic := Topic,value := V}})
        when Topic=:=<<"round_offsets">>;Topic=:=<<"round_applied">> ->
    case swarm_membership:published_status() of
        #{id := Device} when Topic=:=<<"round_offsets">> -> ba_calibration:event({values,A,V});
        #{id := Device} -> ba_calibration:event({applied,A,V});
        _ -> ok
    end;
gossip_event(_) -> ok.

valid_values(#{<<"round">> := Id,<<"split">> := Split,<<"offsets">> := Rows}=V)
        when map_size(V)=:=3,is_boolean(Split),is_list(Rows),length(Rows)=<33 ->
    true=swarm_hex:valid(Id,32),
    true=lists:all(fun([Slot,Ms]) -> is_integer(Slot) andalso Slot>=0 andalso Slot=<128 andalso is_number(Ms) andalso abs(Ms)=<10000;
                      (_) -> false end,Rows),
    ok.
valid_applied(#{<<"round">> := Id,<<"status">> := Status}=V) when map_size(V)=<3 ->
    true=swarm_hex:valid(Id,32),
    true=lists:member(Status,[<<"applied">>,<<"kept">>,<<"failed">>,<<"measured">>]),
    case maps:get(<<"reason">>,V,<<>>) of R when is_binary(R),byte_size(R)=<100 -> ok end.

valid_offset(#{<<"channel">> := C,<<"ms">> := Ms}=V) when map_size(V)=:=2,is_integer(C),C>=1,C=<255,
                                                         is_number(Ms),abs(Ms)=<10000 -> ok.

%% Twelve bytes a thing: channel, locked, when, and three centimetre coordinates.
valid_places(#{<<"from">> := From,<<"rows">> := Rows}=R)
        when map_size(R)=:=2,is_binary(Rows),byte_size(Rows)=<480,byte_size(Rows) rem 12=:=0 ->
    true=swarm_hex:valid(From,64),ok.

valid_volume(#{<<"round">> := Id,<<"volume">> := V}=R) when map_size(R)=:=2,is_integer(V),V>=1,V=<100 ->
    true=swarm_hex:valid(Id,32),ok.

valid_record(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals">> := Arrivals}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_list(Arrivals),length(Arrivals)=:=Good ->
    %% Slots count silent switch slots too, so a slot may exceed Total.
    true=lists:all(fun([Slot,Us,SNR]) -> is_integer(Slot) andalso Slot>=1 andalso Slot=<128 andalso
                       is_integer(Us) andalso abs(Us)<1200000 andalso is_integer(SNR) andalso SNR>=0 andalso SNR=<200;
                      (_) -> false end,Arrivals),ok;
valid_record(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals_bin">> := Bin}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_binary(Bin),byte_size(Bin) rem 6=:=0,
             byte_size(Bin) div 6=<Good,byte_size(Bin)=<768 ->
    true=lists:all(fun({Slot,Us,SNR}) -> Slot>=1 andalso Slot=<128 andalso abs(Us)<1200000 andalso SNR=<200 end,
                  [{Slot,Us,SNR} || <<Slot:8,Us:32/signed,SNR:8>> <= Bin]),ok;
valid_record(#{<<"failed">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)=<640 -> ok;
%% Overlapping groups can measure against the same participating output.
%% Older players reject the extra field and stay out of the round.
valid_record(#{<<"members">> := [First|_],<<"reference">> := First,<<"sound">> := <<"solfeggio">>}=V)
        when map_size(V)=:=3 -> valid_record(maps:remove(<<"reference">>,V));
%% A round's members apply what it measured only when they are told to.
valid_record(#{<<"apply">> := true}=V) when map_size(V)=:=1 -> ok;
%% check: it plays with the delays applied, to hear what is left over.
valid_record(#{<<"check">> := true,<<"apply">> := false}=V) -> valid_record(maps:remove(<<"check">>,V));
%% apply false: a round that only measures. Builds before 2026-12-28 apply every
%% round and refuse this record, so they stay out of one that must change nothing.
valid_record(#{<<"members">> := _,<<"apply">> := false}=V) when map_size(V)=:=2 -> valid_record(maps:remove(<<"apply">>,V));
valid_record(#{<<"members">> := _,<<"sound">> := <<"solfeggio">>}=V) -> valid_record(maps:remove(<<"sound">>,V));
valid_record(#{<<"members">> := Members}=V) when map_size(V)=:=1,is_list(Members),Members=/=[],length(Members)=<8 ->
    true=lists:all(fun(Id) -> swarm_hex:valid(Id,64) end,Members),ok;
%% Turns and moving sounds (ba_cues), packed; their largest forms still fit one record.
valid_record(#{<<"for">> := For,<<"start_ms">> := Start,<<"turns">> := Turns}=V)
        when map_size(V)=:=3,is_integer(Start),Start>0,
             is_binary(For),byte_size(For)>0,byte_size(For)=<64,byte_size(For) rem 8=:=0,
             is_binary(Turns),byte_size(Turns)>0,byte_size(Turns)=<544,byte_size(Turns) rem 17=:=0 ->
    N=byte_size(For) div 8,
    true=lists:all(fun(B) -> B end,
        [I<N andalso At=<600000 andalso Ms=<30000 andalso Db>=-8000 andalso Db=<0 andalso Delay=<150000
         andalso F1=<20000 andalso F2=<20000 andalso Level>=-8000 andalso Level=<-1200
         || <<I,At:24,Ms:16,Db:16/signed,Delay:24,F1:16,F2:16,Level:16/signed>> <= Turns]),ok;
valid_record(#{<<"for">> := For,<<"start_ms">> := Start,<<"ms">> := Ms,<<"path">> := Path,<<"notes">> := Notes,<<"speakers">> := Speakers}=V)
        when map_size(V)=:=6,is_integer(Start),Start>0,is_integer(Ms),Ms>=1000,Ms=<30000,
             is_binary(For),byte_size(For)>0,byte_size(For)=<64,byte_size(For) rem 8=:=0,
             is_binary(Path),byte_size(Path)>=12,byte_size(Path)=<192,byte_size(Path) rem 6=:=0,
             is_binary(Notes),byte_size(Notes)>0,byte_size(Notes)=<256,byte_size(Notes) rem 4=:=0,
             is_binary(Speakers),byte_size(Speakers)>0,byte_size(Speakers)=<200,byte_size(Speakers) rem 10=:=0 ->
    N=byte_size(For) div 8,
    true=lists:all(fun(B) -> B end,[At<Ms andalso (Hz=:=0 orelse (Hz>=50 andalso Hz=<12000)) || <<At:16,Hz:16>> <= Notes]),
    true=lists:all(fun(B) -> B end,[I<N andalso C>=1 andalso C=<8 || <<I,C,_:8/binary>> <= Speakers]),ok;
%% Bluetooth: a bit per output; absent from Devices before 2026-12-21.
valid_record(#{<<"ready_ms">> := T,<<"outputs">> := N,<<"onboard">> := M,<<"switch">> := W,<<"reach_mm">> := R}=V)
        when map_size(V)=:=5 orelse map_size(V)=:=6,is_integer(T),T>0,is_integer(N),N>=0,N=<16,is_integer(M),M>=0,M<(1 bsl N),
             is_integer(W),W>=0,(W=:=0 orelse W<N),is_integer(R),R>=10,R=<1000 ->
    true=case maps:find(<<"bluetooth">>,V) of
        error -> map_size(V)=:=5;
        {ok,B} -> is_integer(B) andalso B>=0 andalso B<(1 bsl N)
    end,ok;
valid_record(#{<<"start_ms">> := Start,<<"stack">> := Stack}=V)
        when map_size(V)=:=2,is_integer(Start),Start>0,is_list(Stack),Stack=/=[],length(Stack)=<8 ->
    true=lists:all(fun([Id,N,M,W,R|B]) -> swarm_hex:valid(Id,64) andalso is_integer(N) andalso N>=1 andalso N=<16
                                         andalso is_integer(M) andalso M>=0 andalso M<(1 bsl N)
                                         andalso is_integer(W) andalso W>=0 andalso (W=:=0 orelse W<N)
                                         andalso is_integer(R) andalso R>=10 andalso R=<1000
                                         andalso case B of [] -> true; [X] -> is_integer(X) andalso X>=0 andalso X<(1 bsl N); _ -> false end;
                      (_) -> false end,Stack),
    %% A switching Device's silent slot counts too.
    true=lists:sum([N+min(W,1) || [_,N,_,W|_] <- Stack])=<128,ok.

%% A Device's place in a round, and what its reference microphone heard.
valid(#{<<"group">> := Id,<<"heard">> := B,<<"role">> := Role,<<"position">> := Position}=V)
        when map_size(V)=:=4,is_binary(B),byte_size(B)=<640,byte_size(B) rem 5=:=0 ->
    true=swarm_hex:valid(Id,32) andalso valid_placement(Role,Position),
    true=lists:all(fun([Slot,Us,SNR]) -> Slot>=1 andalso Slot=<128 andalso abs(Us)<1200000 andalso SNR=<200 end,arrivals(V)),
    ok.
arrivals(#{<<"heard">> := B}) -> [[Slot,Us,SNR] || <<Slot:8,Us:24/signed,SNR:8>> <= B].

valid_placement(Role,Position) ->
    is_binary(Role) andalso byte_size(Role)=<32 andalso is_list(unicode:characters_to_list(Role))
    andalso (Position=:=[] orelse (is_list(Position) andalso length(Position)=:=3
        andalso lists:all(fun(X) -> is_number(X) andalso abs(X)=<10000 end,Position))).

valid_loudness(#{<<"group">> := Id,<<"levels">> := L,<<"volumes">> := V}=R)
        when map_size(R)=:=3,is_binary(L),byte_size(L)=<384,byte_size(L) rem 3=:=0,is_binary(V),byte_size(V)=<16 ->
    true=swarm_hex:valid(Id,32),
    true=lists:all(fun({S,Db}) -> S>=1 andalso S=<128 andalso abs(Db)=<3000 end,[{S,Db} || <<S:8,Db:16/signed>> <= L]),
    true=lists:all(fun(P) -> P=<100 orelse P=:=255 end,binary_to_list(V)),ok.
