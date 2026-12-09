# Session time and Response time

## Session time is UTC (owner model, 2026-11-20)

Every Device reads UTC for itself. Nobody follows anybody: there is no clock
master, handover, sample protocol or time permission. Millisecond accuracy is
enough for now (owner decision 2026-11-20).

`ba_clock` (one gen_server per Session scope):

- starts usable at once from the Device's system clock;
- asks a time server (`clock_reference`, default `{ntp,"ntp.metas.ch"}`) at
  start and then every five minutes (`clock_interval_ms`, default 300000;
  owner 2026-12-01). Each read is a burst of four SNTP queries; the reply with
  the shortest round trip wins, because path asymmetry grows with delay.
  `status/0` counts the readings that came from the server (`ntp_readings`);
- maps Erlang monotonic time to UTC. Corrections up to 50 ms slew at
  `clock_slew_ppm` (default 500); larger ones, such as the first server
  answer after a wrong system clock, step;
- on an unreachable server keeps its mapping and shows `last_error`; on a
  kiss-of-death reply stops asking. `clock_reference => system` uses only the
  system clock;
- reads the system clock again at once after a resume (the audio receiver)
  or a network change (the host's `network_changed` command, every Session;
  wired 2026-12-01), then asks the server, since the monotonic clock may have
  paused. A resync replaces the scheduled read or reuses the in-flight query.

Playback between Devices no longer depends on both Devices' UTC: each listener
measures its stream's sender directly and places the stream on its own clock
(the native stream clock mapping). UTC needs to be only roughly right.

Readers use `session_time/1` and `presentation/1` (times plus the Response
time); `status/0` feeds the monitor and diagnostics. The audio engine receives
the mapping once per reading (`ba_audio_engine` clock probes, no timer between)
and converges by rate until the next reading, never by a step.

Measured from one Mac (2026-11-20, 12 queries to ntp.metas.ch): most readings
agree within ±0.5 ms; slow replies (round trip 54–65 ms against the usual 47)
were off by 3–8 ms, which the minimum-delay burst filters. The difference
between two Devices on different networks has not been measured.

## Response time

The delay between capture and playback that every speaker in the Session uses:
sample n plays at its capture time on its sender's line (from the stream's
RTCP sender reports) plus the Response time.

**Setting.** A Session record, `response_setting`, carries the effective delay
(`response_ms`, 0–5000 ms) and whether adjustment is automatic (`automatic`);
the newest revision from any author stands . New Sessions start in
Automatic at 1,500 ms. OpenSound offers
Automatic, 350 ms and 5 s. Selecting a fixed value pins the shared delay.
Returning from a fixed delay to Automatic restarts at 1,500 ms.
Grant holders write selections directly and on_air holders can request them.
Every listener contributes measurements regardless of privileges. The Device API accepts a whole number of
milliseconds or the string `"automatic"` in the `offset` command's
`offset_ms` field.

**Measurement.** `ba_response_time` (one gen_server per Session scope) follows
the one gossip pattern ([architecture](ARCHITECTURE.md#session-gossip-the-river)):

- The audio engine collects timing samples locally for speakers that are
  enabled for playback. Its `response` command drains each speaker's sample
  count and exact sum in nanoseconds, alongside its diagnostic percentiles.
- Each playing Device reports its newest batch as an observation: a signed
  `response` note with the count, the sum and a revision (its Session time in
  milliseconds). Reports are timed by Trickle (`ba_trickle`, RFC 6206): the
  Device's first active subscription starts the 250 ms interval, which doubles
  up to 3 s. Batches are measured locally; the Session hears one only as a
  cry for help: when the Device's delay plus Automatic's margin is above the
  Response time in force, so the setting must rise. It repeats while the delay
  changes by 25 ms, or every 6 s while help is still needed. A Device whose
  audio arrives in time stays quiet, also while playing (gossip should be
  quiet when nothing changes; reports from everyone grew with Devices squared,
  1.44M arrivals in 110 s at 150 Devices, 2026-12-06). Lowering the setting
  uses only the writer's own measurements. Reporting stops with the last
  stream.
- `ba_observations` keeps the newest batch per Device. For diagnostics, it
  weights each batch by age with a 20 s half-life and discards batches below
  1% weight. Automatic adjustment uses the slowest listener average from
  reports no more than 12 seconds old.
- Signed `playback` notes report playback starts, stops and changes in playback
  failure state. The Device snapshot exposes the last known playback state for
  its listed Devices. These notes update playback state. Timing reports drive
  the automatic estimate, and playback notes leave the reporting timers running.

**Automatic adjustment.** `ba_response_time.erl` owns the timing policy,
measurement, and selection rules. The Session process stores signed settings
through the shared record store. Take the highest fresh listener average `d` in
milliseconds. The estimated target is `d + margin`, where
`margin = 300 × ln(1 + d / 200)`. The threshold is
`max(25, margin / 4)`. Calculated values round to whole milliseconds and
Automatic targets stay between 400 ms and 5 seconds.

- Hold the initial 1,500 ms for 5 seconds of measurements before lowering it.
- When the target exceeds the current setting by more than the threshold,
  immediately add twice the threshold. Gather measurements for 5 seconds
  and settle on the new target.
- When the target drops below the current setting by more than the threshold,
  keep the setting for 10 seconds. Apply the lower value if the drop holds.
  An increase can interrupt a pending decrease.

New reports update the estimate without restarting its deadline. If reports
go stale, keep the current setting. A Device changing networks pauses its own
reports for 10 seconds while healthy listeners keep reporting.

The grant holder with the lowest Device ID among the known, unbanned grant
holders publishes automatic changes. If that Device is offline, Automatic
holds its last value. The writer also checks the setting revision before
applying an adjustment so a queued calculation cannot override a newer
selection.

## Validation limits

Implementation and graph counters do not prove physical speaker alignment.
Use the current regression and matching-platform listening checks; historical
measurements and proposals are archived with the earlier plan.
