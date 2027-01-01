%% The test sounds this Device knows are about to play, on which speaker and
%% when, so that a view can show them. Only plans: nothing is measured here. A
%% debug line in Chat (topic sounds) says there is something new to read.
-module(ba_sounds).
-export([planned/1,coming/0]).
%% device: the first 16 hex digits of its ID. at: Session time in ms. f1, f2:
%% the pitch from start to end in Hz, 0 for noise. level: 0 to 1. raw: played without
%% the speaker's delay correction, as a calibration run is, so heard late by it.
-define(MOST,800).

planned([]) -> ok;
planned(Sounds) ->
    Now=now_ms(),
    Kept=[S || #{at := At,ms := Ms}=S <- known(),At+Ms>Now],
    persistent_term:put(key(),lists:sublist(Sounds++(Kept--Sounds),?MOST)),
    #{id := Self}=swarm_session:published_status(),
    swarm_chat:notice(sounds,Self,<<"is about to play test sounds.">>,debug).

%% Those still to come or sounding, each with in_ms, its start from now.
coming() ->
    Now=now_ms(),
    [(maps:remove(at,S))#{in_ms => At-Now} || #{at := At,ms := Ms}=S <- known(),At+Ms>Now].

known() -> persistent_term:get(key(),[]).
key() -> {?MODULE,swarm_session_scope:current()}.
now_ms() -> case swarm_clock:session_time(erlang:monotonic_time(nanosecond)) of {ok,Ns} -> Ns div 1000000;_ -> 0 end.
