%% Audio as the streams' payload (ba_stream_payload): media workers on the
%% native engine, and the engine commands streams need.
-module(ba_audio_payload).
-behaviour(ba_stream_payload).
-export([start_media/1,ready/0,media/0,available/0,engine/0,
         hold_output/3,stop_speaker/3,measure/1,output_correction_ms/0,primary_progress/1,upstreams/2,broadcast_source/0]).

start_media(Args) -> ba_audio_sup:start_media(Args).
ready() -> ba_audio_sup:ensure_started().
media() -> ba_audio_sup:media().
available() -> ba_audio_engine:available().
engine() -> swarm_session_scope:whereis(ba_audio_engine).
hold_output(Engine,Hold,Keep) -> ba_audio_engine:send_command(Engine,#{op => hold_output,hold => Hold,keep => Keep}).
stop_speaker(Engine,Ssrc,Owner) -> ba_audio_engine:send_command(Engine,#{op => stop_speaker,ssrc => Ssrc,owner => Owner}).
measure(Engine) -> ba_audio_engine:send_command(Engine,#{op => response}).
output_correction_ms() -> ba_audio_engine:output_correction_ms()+ba_session_alignment:ms().
primary_progress(Engine) -> ba_audio_engine:send_command(Engine,#{op => primary_progress}).
upstreams(Engine,Feeds) -> ba_audio_engine:send_command(Engine,Feeds#{op => upstreams}).
%% System audio: every Device's broadcast has this source key.
broadcast_source() -> <<"default-output">>.
