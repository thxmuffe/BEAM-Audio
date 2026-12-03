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
(PLAN "Playback clock"). UTC needs to be only roughly right.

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
the newest revision from any author stands (PLAN 4d). New Sessions start in
Automatic at 150 ms. OpenSound offers
Automatic, 250 ms and 5 s. Selecting a fixed value pins the shared delay.
Returning to Automatic starts at the current value and resumes adjustment.
Grant holders write selections directly and on_air holders can request them.
Any member can submit a measured adjustment because microphone publication
needs no on_air privilege. The Device API accepts a whole number of
milliseconds or the string `"automatic"` in the `offset` command's
`offset_ms` field.

**Measurement.** `ba_response_time` (one gen_server per Session scope) follows
the one gossip pattern ([PLAN 4b](PLAN.md)):

- The audio engine collects timing samples locally for speakers that are
  enabled for playback. Its `response` command drains each speaker's sample
  count and exact sum in nanoseconds, alongside its diagnostic percentiles.
- Each playing Device reports its newest batch as an observation: a signed
  `response` note with the count, the sum and a revision (its Session time in
  milliseconds). Reports are timed by Trickle (`ba_trickle`, RFC 6206): a new
  playback starts at 250 ms, quiet intervals double up to 3 s, and a report is
  skipped when two other Devices reported within 10 % (or 2 ms) of this
  Device's last value in the same interval. The last stream stopping stops
  reporting.
- `ba_observations` keeps each Device's newest batch only, so a note that
  arrives by several routes counts once, and weighs it by age with a 20 s
  half-life; observations below 1 % weight are forgotten. The measured value
  is the weighted sum divided by the weighted count.
- Signed `playback` notes report playback starts, stops and changes in playback
  failure state. The Device snapshot exposes the last known playback state for
  its listed Devices.

**Automatic adjustment.** In Automatic, a Device with at least one unpaused published input
(system capture, microphone or any other source) asks for **2.5 times the
measured Session mean**, rounded once to integer milliseconds and capped at
5000 ms. For example, 45 ms gives 113 ms. It is checked whenever a report, the
playback state, the inputs or the signed setting change, and each new value is
asked for once. It changes nothing unless audio is streaming (some Device
reports playing), at least two reports have arrived and the signed setting is
ready.

A network switch is not a reason to change it (owner, 2026-11-28). When a
Device's addresses change, and again when its audio connection returns, it
discards its current timing window and for 10 seconds neither reports nor
accepts reports made in that time. Late packets from the switch therefore
never raise the Session's setting.

The existing authenticated request/approval path applies: a grant holder signs
the setting, while another Device requests that change from a grant holder.
Without a reachable grant holder, requests cannot change the shared setting.
Identical settings do not create new signed revisions. Grant holders check
the signed mode when processing a measurement, so an adjustment already in
flight cannot change a fixed delay.

## Not yet verified

Playback reporting and automatic adjustment have yet to be observed on real
Devices.
