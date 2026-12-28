%% A round's sweeps are timed by each Device's own clock, but music follows its
%% sender's. The difference would count as a late speaker, so every member
%% subtracts how far the same reference clock is from its own.
-module(ba_calibration_clock).
-export([read/2,reference/3]).
-define(PROBES,5).

%% {Which clock, that clock minus this Device's in ms}. Read as the round begins,
%% while the engine still plays, and valid while the engine holds its clock.
read(Engine,Self) ->
    View=ba_stream_host:published_snapshot(),
    %% The periodic snapshot can predate the first sender clock measurement.
    Speakers=case ba_audio_engine:command(Engine,#{op => stream_stats}) of
        {ok,#{speakers := Rows}} -> Rows;
        _ -> []
    end,
    case reference(Self,View,Speakers) of
        unknown -> {utc,utc(Engine)};
        Known -> Known
    end.

%% Everyone picks the same sender: of those on air, the one with the lowest ID.
reference(Self,View,Speakers) ->
    Own=[Self || maps:get(broadcast_incarnation,View,null)=/=null],
    case lists:sort(Own++ba_stream_host:on_air_offers(View)) of
        [Self|_] -> {self,0.0};
        [Sender|_] ->
            Streams=[Id || #{device := D,ssrc := Id} <- maps:values(maps:get(subscriptions,View,#{})),D=:=Sender],
            case [Us || #{ssrc := Id,sender_clock_us := Us} <- Speakers,lists:member(Id,Streams)] of
                [Us|_] -> {sender,Us/1000};
                [] -> unknown
            end;
        [] -> unknown
    end.

%% Nobody on air, or not measured yet: Session time as this Device last read it.
utc(Engine) ->
    Probes=[begin
        Sent=erlang:monotonic_time(nanosecond),
        Reply=ba_audio_engine:command(Engine,#{op => clock}),
        Received=erlang:monotonic_time(nanosecond),
        {Received-Sent,(Sent+Received) div 2,Reply}
    end || _ <- lists:seq(1,?PROBES)],
    case lists:sort([{Rtt,At,Now} || {Rtt,At,{ok,#{session_ns := Now}}} <- Probes,is_integer(Now)]) of
        [{_,At,Now}|_] ->
            case ba_clock:session_time(At) of
                {ok,Utc} -> (Utc-Now)/1.0e6;
                _ -> 0.0
            end;
        [] -> 0.0
    end.
