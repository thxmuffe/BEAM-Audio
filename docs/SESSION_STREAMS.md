# Audio Sources, Streams and Subscriptions

A Source describes published audio, its format and incarnation. A Subscription
is a receiver's current intent; a Media Session is a temporary transport attempt.
Keep their lifetimes separate. The shared runtime negotiates formats, permissions,
local Contracts/consent and authenticated session context before starting media.

Microphone capture follows the local Device's consent. System audio publication
also requires the Session's `on_air` privilege. Both are the publisher's
signed promise (`publication:<source>` in `ba_gossip`). It contains
the source descriptor and incarnation that a listener uses to start an
addressed subscription, or null when the source went off air. It stays in
force until the publisher promises otherwise: nothing repeats it and nothing
expires it, and a Device that joins later gets it from a neighbour. The first
local publication also asks for a meter refresh. A publisher that vanishes
without going off air is not yet detected (PLAN 4b: reachability).

The native engine sends FLAC over SRTP on ICE connections, at the capture
device's own sample rate. Stream offers name `engine_flac_srtp_v3`. Stream
setup includes the sender's packet index and a recent stream position; the
sender's RTCP sender reports place stream positions on the Session timeline.
Erlang owns eligibility, stream lifetime and timing policy. The engine
buffers, recovers and decodes packets, then schedules playback from the
sample position, the sender's reported line and the Session's Response time,
resampling once to the output device. The speaker mixer averages contributions from enabled inputs
to keep the final mixed signal in full-scale range. The speaker meter measures
that final signal.

The engine reports SRTP replay rejections as bounded `duplicate_observations`
batches. Each observation contains the incoming ICE connection ID, SSRC, RTP
sequence and timestamp, wire size, local arrival time in nanoseconds and
`replay` or `too_old` as its reason. `first_conn`, `first_arrival_ns` and
`first_timely` are present when the wire bytes match a recently authenticated
packet. `first_timely` means the first copy reached the playback buffer before
its block was due. This
distinguishes copies from another route from retries on the same connection;
unmatched observations alone cannot be used to select a route.
`ba_audio_engine:duplicate_observations(EnginePid)` returns the latest batch
and its cumulative `dropped` count, or `undefined` before the first batch.
The packet thread records metadata without waiting for the reporter.

For multipath audio, connected media workers register their neighbour and
connection with the receiver. Inputs with the same SSRC are grouped for route
selection. Workers sharing a stream and key use one native receiver, whose
replay window identifies duplicate packets. The selector holds an input after 16 consecutive
duplicate packets confirm that another input was timely and supplied the
same audio. It probes a held input after five seconds, with the current
input still active. Removing the active input wakes a standby immediately.
A signed, addressed `observation:<source>` message reports duplicate audio
or that audio is needed again for a matching attempt. The provider chooses how
to respond. Its current policy pauses or resumes packet delivery while keeping
ICE and the subscription open. The ordinary subscription still starts one upstream
worker. Multiple upstream workers and a Session-level diamond have not yet
been exercised through the normal subscription path.

Pause, unsubscribe, consent withdrawal, Contract revocation and source incarnation
changes fence affected media. Recovery negotiates a fresh eligible attempt instead
of replaying stale buffers. The sender accepts a new attempt for the same
authenticated Subscription and current Contract without waiting for the old ICE
connection to fail. A failed signaling send can retry on the next audio tick
when Reception reconnects. Subscription intent is scoped to the live Session.
No PID, socket, device deadline or live buffer is durable membership evidence.

The app Device Handler starts eligible audio Workers from desired settings.
Speaker receive, microphone capture and system capture are separate actions.
The Web UI submits commands; the browser itself does not carry audio.

See [audio engine](AUDIO_ENGINE.md), [clock](SESSION_TIME.md),
[Session policy](SESSION_MEMBERSHIP.md) and [current validation](PROGRESS.md).
