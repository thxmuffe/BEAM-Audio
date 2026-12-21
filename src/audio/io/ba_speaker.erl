%% One stream played by the engine's speaker at the Session's Response time:
%% starting it, moving it when the Response time changes, stopping it. A
%% received stream (ba_media_session) and an on-air Device's own broadcast
%% (ba_audio_capture) both play this way, through the engine's normal receive
%% buffer. The caller's process owns the speaker; these are only its steps.
-module(ba_speaker).
-export([start/2,follow/3,stop/3]).

%% Stream: ssrc, rate, position, packet_index, key, gain, and owner when the
%% engine should tie the speaker to one attempt. Opening the OS audio session
%% may take seconds, so the reply comes later: {Request, Delay}, to match with
%% gen_server:check_response/2. waiting when there is no Response time yet.
-spec start(pid(),map()) -> {gen_server:request_id(),non_neg_integer()} | waiting.
start(Engine,Stream) ->
    case ba_response_time:presentation([]) of
        {ok,#{offset_ms := Delay}} ->
            Command=(maps:with([ssrc,rate,position,packet_index,key,gain,owner],Stream))#{op => start_speaker,delay_ms => Delay},
            {ba_audio_engine:send_command(Engine,Command),Delay};
        _ -> waiting
    end.

%% The Response time can change while playing: the speaker moves in place, so
%% the output device and the OS audio session stay open. {New, EngineReply}
%% when it moved from Old; unchanged otherwise.
follow(Engine,Ssrc,Old) ->
    case ba_response_time:presentation([]) of
        {ok,#{offset_ms := New}} when New=/=Old ->
            {New,ba_audio_engine:command(Engine,#{op => delay,ssrc => Ssrc,delay_ms => New})};
        _ -> unchanged
    end.

%% Stop playing Ssrc (owned by Owner, or undefined); an engine that is gone or
%% slow does not hold up the caller.
stop(Engine,Ssrc,Owner) ->
    Command=case Owner of undefined -> #{op => stop_speaker,ssrc => Ssrc};_ -> #{op => stop_speaker,ssrc => Ssrc,owner => Owner} end,
    try ba_audio_engine:command(Engine,Command,1000) catch exit:_ -> ok end,ok.
