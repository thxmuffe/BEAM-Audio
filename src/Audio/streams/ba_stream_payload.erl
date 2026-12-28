%% What a stream carries, behind one interface: the audio engine now, video
%% later. Streams set up and choose connections; the payload moves the data
%% and plays it. The Device names the payload module in its application
%% environment (`stream_payload`), as it names gossip owners, so streams never
%% name the layer above them.
%%
%% A media worker (start_media/1) tells its owner, the stream host:
%%   {media_signal,W,Message}      its endpoint for the attempt, to send on
%%   {media_transport,W,open}      the connection is open
%%   {media_connection,W,Info}     its state, for the graph
%%   {media_input,W,Ssrc,Conn,Peer} / {media_input_closed,W}
%%                                 an input of a stream appeared or went
%%   {media_fresh,W,Boolean}       data arrives on time, or stopped
%%   {media_measurement,Name,Ms}   a timing, such as speaker_start_ms
%% The payload's engine sends payload_ready when it (re)starts, and its
%% connection events ({ba_audio_engine,Engine,Event}: input_stalled,
%% input_source, duplicate_observations) for failover (ba_stream_routing).
-module(ba_stream_payload).
-export([start_media/1,ready/0,media/0,available/0,engine/0,
         hold_output/3,stop_speaker/3,measure/1,output_correction_ms/0,primary_progress/1,upstreams/2,broadcast_source/0]).

%% A media worker for one connection; it reports to the caller (owner).
-callback start_media(Args :: map()) -> {ok,pid()} | {error,term()}.
%% Start the payload's processes if they are not running.
-callback ready() -> term().
%% The running media workers.
-callback media() -> [pid()].
%% Whether this Device can carry the payload at all (the engine is installed).
-callback available() -> boolean().
%% The process that sends the payload's events to streams, if it runs.
-callback engine() -> pid() | undefined.
%% Keep the output open while a stream should play (Hold) or while the
%% speaker is on in a live Session (Keep).
-callback hold_output(Engine :: pid(),Hold :: boolean(),Keep :: boolean()) -> term().
%% Stop what one ended attempt left playing, without waiting for the engine.
-callback stop_speaker(Engine :: pid(),Ssrc :: term(),Owner :: term()) -> term().
%% Ask for the delays measured since the last call (Response time); the reply
%% comes as a gen_server response to the returned request.
-callback measure(Engine :: pid()) -> gen_server:request_id().
%% How much earlier this Device plays than scheduled, from calibration (ms).
-callback output_correction_ms() -> number().
%% Ask how far the playing connection of a stream has got (standby failover).
-callback primary_progress(Engine :: pid()) -> gen_server:request_id().
%% Which connections feed a stream, and which of them plays.
-callback upstreams(Engine :: pid(),#{ssrc := term(),conns := [term()],primary => term()}) -> term().

%% The source a Device puts on air for the whole Session (audio: its system
%% output). Its offer is what listeners subscribe to by default.
-callback broadcast_source() -> binary().

payload() -> swarm_settings:component(stream_payload).

start_media(Args) -> (payload()):start_media(Args).
ready() -> (payload()):ready().
media() -> (payload()):media().
available() -> (payload()):available().
engine() -> (payload()):engine().
hold_output(Engine,Hold,Keep) -> (payload()):hold_output(Engine,Hold,Keep).
stop_speaker(Engine,Ssrc,Owner) -> (payload()):stop_speaker(Engine,Ssrc,Owner).
measure(Engine) -> (payload()):measure(Engine).
output_correction_ms() -> (payload()):output_correction_ms().
primary_progress(Engine) -> (payload()):primary_progress(Engine).
upstreams(Engine,Feeds) -> (payload()):upstreams(Engine,Feeds).
broadcast_source() -> (payload()):broadcast_source().
