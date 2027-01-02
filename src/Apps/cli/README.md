# beamaudio-cli

By default `beamaudio` runs each headless Device in an independent unnamed Erlang VM using
production Session gossip, clocks, OS audio and Device Handler automation. No
AVOIN UI is required. This first version runs/manages processes locally on
macOS; it does not deploy or launch processes on remote machines.

`beamaudio --version` prints this BEAM Audio's version: 0.<commits>, the commit
(`+`: with uncommitted changes) and when it was compiled, in UTC. `beamaudio` (status) shows each running Device's
own, which stays older until you restart that Device.

The [combined command tree](ba_cli.erl) uses
[Swarm handlers](swarm_cli.erl) for membership, inspection and Device calls.
Swarm owns the local socket and checks network coverage and connectivity.
BEAM Audio starts the engine, controls playback and calibration, and adds
stream history, speaker checks and monitor output. Both use the same
`beamaudio` executable.

Use `beamaudio --responsetime 200` to set the Session response time in
milliseconds (0–10000). This requires permission to change the Session setting.
A launcher with a response controller can also select `automatic` or
`automatic-4` through `automatic+4`. Check `help responsetime` for availability.

Use `beamaudio /ai QUESTION` to [ask an AI about a Device](../assistant/README.md).

## Neighbour experiments

```sh
beamaudio neighbours --devicename Mac
beamaudio neighbours avoid iPhone --devicename Mac
beamaudio neighbours allow iPhone --devicename Mac
beamaudio neighbours prefer iPhone --devicename Mac
beamaudio neighbours reset --devicename Mac
```

Use a unique name visible in the local snapshot or a Device ID. After
Forget, use the saved ID printed by `neighbours` if the name is gone.
An unambiguous ID prefix also works. Avoid disconnects this pair and persists
in this Swarm until Allow. Allow permits future admission without forcing
a link. Prefer sets a single preferred spare for repair. Reset clears
experimental preferences for this run and leaves avoidance intact.
For multiple roles or proximity bands use [set_neighbourhoods](../../Swarm/README.md#runtime-neighbour-preferences)
through `beamaudio call device`.

## Shared VM tests

Use `--beamvm shared` on `new device` or `devices` to run silent Swarm
Devices together. The default is `--beamvm separate`. For example, with
a Monitor already running in a test Session, use

```sh
beamaudio devices 4 --beamvm shared
beamaudio status --json
beamaudio devices 0 --yes
```

The option applies to newly started Devices. It leaves running Devices
where they are. All shared Devices in one `BA_CLI_HOME` use the same host
and inherit its startup environment. Each retains its usual identity,
settings, Session trees and CLI endpoint. Subsequent commands select by
Device name as usual. Inspect a snapshot's `managed.os_pid` and
`managed.beamvm` to check placement. Stop and kill target a single Device
through its endpoint. The host exits when empty. A VM failure affects
every Device sharing it.

Use separate VMs for audio, web, the Monitor, relay-only tests and separate
process failure tests. Shared Devices use normal Reception and ICE paths.
Sharing a VM does not bypass the network or imply lower latency.

## Build

From BEAM-Audio, with the existing OTP 29/rebar3/Xcode/native prerequisites:

```sh
./build.sh core
export PATH="$PWD/scripts/cli:$PATH"
beamaudio help
beamaudio help new
```

The source-tree escript uses OTP's `argparse` and the compiled core modules.
The native audio helper is under `builds/Audio/`; OTP itself comes from the
installed `erl`. No product checkout is required. Build with `./build.sh` as in
the core build guide. Nothing is installed globally, launched or captured by
building. Standalone release distribution and Windows launch support are later.

## Windows

The `beamaudio` command uses `scripts/cli/beamaudio.cmd` on Windows.
This launcher prefers the pinned OTP from `./build.sh`
(`builds\intermediates\Windows\otp`) and passes all arguments through:

```bat
scripts\cli\beamaudio.cmd monitor --metrics --invitation-file C:\private\session-link.txt
```

Monitor, inspect, call, wait, get, history, stop and kill work as on macOS
(`cli-smoke.py`, `cli-api-integration.py`). Windows CLI audio and Session
calibration use the same WASAPI engine as the app, built into
`builds/Audio/ba_audio_engine.exe`.
Windows OTP has no Unix-domain sockets in `gen_tcp`, so each Device listens on a
127.0.0.1 port that it writes into its `running.json`; every request must still
carry the random instance secret from that per-user record. Files rely on the
user profile's ACL rather than POSIX modes.

## Local acoustic calibration on macOS

Use a CLI Device with both calibration permissions enabled and Microphone set to Ask or Always. No invitation
or other Device is needed. From the core root after building the CLI, start a
fresh Device or use the name of an existing one.

```sh
scripts/cli/beamaudio new Room
scripts/cli/beamaudio calibrate Room
scripts/cli/beamaudio stop Room
```

**The second command plays audible sweeps and records the default microphone.**
Use speakers at moderate volume in a quiet room. Grant macOS microphone access
when prompted. Each output plays a four-second 20 Hz to 20 kHz sweep in its
own five-second time slot. All inputs record continuously. Normal playback and outgoing audio are muted temporarily. An active
mix recording or another calibration prevents the measurement.

The command calls the owner-only `calibrate_local` Device method, then
`analysis_result` with the returned `id`. It prints JSON with channel counts,
sample rates, the total number of clipped input samples and a `pairs` array.
Each pair names one `output_channel` and one `input_channel` (numbered from 1,
left then right for stereo). Mono and stereo are supported at 44.1 or 48 kHz.
Channels are the ones Core Audio exposes. Built-in microphone arrays may
appear as a single input.

- `onset_frame` locates the arrival in the continuous recording. `arrival_ms`
  measures it relative to the output callback's predicted speaker time on
  the same host clock. It includes residual hardware delays and can be negative.
- `ir_snr_db`, `strongest_after_ms` and `bands` describe the impulse response.
  Treat `detected: false` as missing data. Detection requires at least 20 dB
  above the noise and an arrival within 200 ms of the predicted time.
  If `clipped` is nonzero, reduce the volume and repeat.

The native engine and analysis program share a temporary local WAV, removed
after analysis. The microphone stays off the network. The command leaves
playback corrections unchanged. It measures no inter-Device distances yet.

A completed round with no clipping and at least one detected path replaces
`~/.beamaudio/calibration.json` atomically. This local CLI file is per OS user. It includes the Device ID, name, measurement timestamp,
rates and channel pairs. Other rounds preserve the previous file.
Open AVOIN's Space view with `avoin ui` and select Space. Positions are assumed.

A neighbour round needs an application that starts it, such as AVOIN. This
repository's Devices take part and are measured. In AVOIN, Chat `/calibrate`
starts one: the typing Device and
its connected neighbours. Busy, observing or non-consenting neighbours count
themselves out. Calibration set to No or a missing input or output skips
the round. Microphone set to No permits speaker-only participation without
opening the microphone. A muted live microphone can still measure with
calibration permission. Each recording Device keeps its
latest measurement in `BA_STATE_DIR/sessions/<Session ID>/session_audio.term`
when persistent storage is enabled. The file belongs to this Device.
Returning through another tab restores it. Forget Session removes it.
An output counts as detected with at least 20 dB above the noise and an
arrival within 1.2 s of the predicted time, so a Bluetooth speaker's
extra half second of latency is still measured.
A Mac plays every physical output device it has, not only the default
output: built-in, Bluetooth, USB, HDMI and similar, but not virtual,
aggregate or AirPlay devices. Its outputs are numbered default device first,
up to 16, and a round has at most 128 slots across its eight Devices.
Windows enumerates every active WASAPI output (including onboard, Bluetooth,
USB and HDMI) and microphone. Each microphone is recorded and analysed on its
own sample clock; `inputs` lists their names, rates and channel numbers, and
each local result pair identifies its `input_device`. An unavailable endpoint
is listed in `skipped_devices` and Chat; interrupted or missing microphones
appear in `input_errors`. Other working microphones can still produce results.
Each Device has room for 16 mono output channels; excess endpoints are reported
explicitly. An iPhone plays one route at a time: on a
Bluetooth speaker it plays those outputs, switches to its own speaker during
one silent slot, then plays that; the silent slot has no result. The
result's `outputs` lists this Device's output devices in channel order
(name, channels, onboard), and each pair has `onboard`: whether that output
is the Device's own speaker, next to its microphone. `reach_mm` gives, per
Device, how far its own speakers are from its microphone at most, by its type:
80 for a phone, 150 for a tablet, 200 for a MacBook, 350 for an iMac. Two-way distances use
onboard outputs only; separate speakers are placed from what every
microphone heard.
`avoin calibrate` starts the same round from the command line,
waits up to 15 minutes and prints this Device's result, or its failure from Chat.
Large hardware configurations take longer because outputs play in sequence.
It waits up to 20 s more for the other members' arrivals. Under `peers` the
result lists what each other member's microphone heard: per detected output,
its slot, Device, channel, arrival and signal above noise. The live round reaches neighbours.
The retained `spatial` promise shares a compact summary across the Session.
Space uses only contributions from the same calibration round.
Large results use a compact reference-microphone summary on the network;
the complete set of local microphone pairs remains in `calibration_results`.
Update every participating Device for rounds above the older 16-slot limit.

List the native audio endpoints without playing or recording:

```sh
beamaudio call audio_devices
```
`calibration_results` returns it, with the saved local measurement:

```sh
scripts/cli/beamaudio call calibration_results Room
```

Session arrivals are relative to the scheduled output time and include
clock and hardware offsets. AVOIN's Space view shows the same results.

`offsets` comes from the application that runs the round. A Device started from
this repository alone has none: it plays so that others can measure it, `offsets` is
empty, and you set `output_correction` by hand.
`offsets` gives, per Device ID, how many ms its playback output (channel 1,
the route normal audio uses) plays later than the median Device in that
round. Two-way readings between onboard speakers cancel distances and
microphone delays. A separate speaker (Bluetooth, HDMI, wired) is assumed
only to be within 15 m: its position and lateness are fitted together from
every microphone, which needs 4 microphones at least 0.3 m apart. With fewer
it shows `{"min": ms, "max": ms, "estimate": ms}`: the range the 15 m allows
and the value its Device applies, for a speaker 2.5 m from the nearest
microphone. Devices on one computer that share a separate speaker get one value. The Device's
`output_correction` remains the hardware baseline. The Session stores
the residual needed to reach the measured offset. In `applied`, `ms` is
the sum of `hardware_ms` and `alignment_ms`. Old automatic corrections
marked with a round but lacking Session identity are ignored. `applied.outputs`
lists the correction of each output this Session has calibrated; `playing`
marks the one in use. It changes with the output. Recalibrate after connecting
an output that is not in the list.
Each pair also says `onboard` and `bluetooth` (Mac and iPhone report
Bluetooth outputs; Windows does not yet). A round
measures playback without the correction, so each value replaces the last.

On macOS, moving to a speaker this Session has never calibrated starts one short
local measurement by itself, if calibration is already allowed: every output plays
a sweep, and the new speaker gets a calibrated built-in speaker's delay plus how
much later it reached the microphone. That includes the longer way through the
air, about 3 ms a metre. It is tried once for each speaker while the Device runs,
and says in Chat if it could not. `calibrate_output` (CLI only) does the same on
demand.

## Runtime measurements

Measurements are opt-in and stay in Device memory. Existing Inspect approval
gates start, stop, record, status and read. With Ask, approve the Inspect request
in the Device's existing Requests UI and retry; No refuses. Changing the policy
to Always permits requests but does not start recording by itself.

```sh
beamaudio measure DEVICE                         # status; starts nothing
beamaudio measure start DEVICE --interval 100
beamaudio measure record DEVICE --name calibration.reference --value '{"frequency_hz":1000}'
beamaudio measure stop DEVICE
beamaudio measure read DEVICE
beamaudio measure read DEVICE --run RUN_ID --after 100 --limit 100
beamaudio measure read DEVICE --all-pages --limit 250
```

For a stopped recording, `--all-pages` writes one JSON page per line.
The first page selects the run. Subsequent pages keep its ID and advance
the cursor. Without this option, read returns a single page as before.

Default sources are `audio,clock,network,runtime`; select them with `--sources`.
Intervals are milliseconds (default 250). The separate sampler follows a fixed
monotonic cadence and skips missed beats instead of issuing catch-up bursts.
Every record has `sequence`, `name`, `value`, UTC `at_us`, `monotonic_us` and
`session`. Periodic `sample` values include the requested source maps and
`scheduled_monotonic_us`, so timing gaps remain visible. Audio observations
include native send/receive summaries and the cache's observation time/age;
faster sampling does not create newer engine data. Missing audio state is
reported as unavailable and sampling never starts an audio engine or hardware.

Gossip envelope handoffs add `network.send` / `network.receive` records with
peer ID and byte count; they exclude packet/message content. Sends mean the
transport accepted the handoff, not proof of delivery. Receives include duplicate
or invalid envelopes. Native media is represented by the sampled audio summaries,
not per-RTP-packet hooks. Existing audio trace incidents add `audio.incident`.

While recording, `gossip.record` rows break down river and neighbour traffic
by `scope` and `topic` family (for example `playback` or `chat`). Each outgoing
row counts intended copies for one publication, forward or new-link greeting
(`published`, `forwarded`, `greeting`). Sum `bytes` directly. It already includes
all copies of the signed record and excludes envelope overhead. Incoming rows
count accepted records as `received`, `duplicate` or `stale` by comparison with
the retained revision. Unretained records always count as received. Use the
network rows above for actual handoffs, rejected input and addressed traffic.
These are two views of the same traffic and should be analysed separately.

Chat rows include the signed record's 128-bit repair fingerprint as hex.
It correlates copies across Devices without storing the message body.

Each successful open-link repair handoff also writes a `gossip.repair` row.
Its `kind` is `digest` (periodic check), `offer` (record fingerprints),
`want` (missing fingerprints) `fold`, `announce`, `prune` or `river` (signed replay). Sum `bytes` for the
sealed envelope cost. These bytes are already in `network.send`. Further
ordinary forwarding by the receiver is counted separately as gossip traffic.
Run `python3 tests/Swarm/control/gossip-load.py --devices 50 --seconds 60 --debug-off`
to measure idle overhead before the peer loss and replacement checks.

New Device measurements can write JSON-compatible metadata/results through
`swarm_measurements:record(Name,Value)`; while stopped/disabled it is a no-op.
Native audio recording references/results can use the same format. PCM and
encoded audio stay in native code; this recorder does not copy/store waveforms.

One run records at a time per Device. The on-demand owner keeps prior runs and
their records in volatile ETS; stopping joins the sampler and keeps the owner
idle for reads. Device exit removes everything. Inspect revocation stops the
sampler and blocks reads; granting approval again does not resume sampling.
There is no disk history, automatic activation, retention policy or analysis
verdict. Memory grows with the requested recording until the Device exits.

`--read` returns `run`, `records`, `next` and `eof`; default run is the latest,
default page size 100 (maximum 250). Supply `next` as `--after` for the next page.
CLI requests target the selected local Device; no new remote Session control
protocol was introduced. Native hosts can use the same public Device API:

```json
{"method":"measurements","action":"start","interval_ms":100,"sources":["audio","clock"]}
```

Other actions are `stop`, `status`, `record` (`name`, `value`) and `read`
(`run`, `after`, `limit`). Run IDs and results remain available across Session
close/new runs while this Device runtime remains alive. These measurements do
not grant capture, playback or calibration permissions or perform those actions.

## Generic Device API calls

The terminal/embedded monitor shows `Clock`: this Device's UTC, where it read
it (time server or system clock) and how long ago, with the time server's error
if it did not answer. Every Device reads UTC itself; see
[Session time](../../../docs/DESIGN.md).
Run Both updates the native apps, not an already-running managed Web Device.
The Mac Web shortcut now stops the existing named Web Device and starts it again
with its existing identity and newly built code. CLI users can do the same with
`scripts/cli/beamaudio stop AVOIN` followed by their
original `new device` command. Do not use `--next-instance` for an update.

One command exposes the declared public Device API, including commands that
have no dedicated CLI switches:

```sh
beamaudio get methods
beamaudio call snapshot AVOIN
beamaudio call device --devicename AVOIN --request '{"method":"speaker_mute","muted":true}'
beamaudio call device --devicename AVOIN --request '{"method":"offset","offset_ms":250,"session":"SESSION_SCOPE_ID"}'
beamaudio call device --devicename AVOIN < request.json
```

`get methods` lists the shared API's public method names. `call device` accepts
one JSON object using the same fields as the app; omitting `--request` or using
`--request -` reads stdin through EOF. Requests are limited to 16 KiB, as in
DeviceWeb. Stdin/file redirection keeps invitations out of shell arguments and
history. JSON output is the normal Device reply; API failures go to stderr with
a nonzero exit code. Numbers, booleans, arrays, nested objects, `request_id` and
`expected_revision` pass through as supplied. Omit `session` for the first open
scope, or pass a scope ID from `list_sessions` to select it explicitly.

The existing owner-local socket, instance check, Session router and Device
argument/privilege/consent validation are reused. A new command declared by
`device_api:commands/0` is automatically callable without another CLI parser
or wrapper. That table lists each command once, with who may send it (app
window, native host, or the CLI only), whether it reads or acts, what it does
and its parameters; the handlers follow it in the same order. This is a JSON adapter to that API, not reflection over Erlang
exports, `apply`, eval or Distributed Erlang. Process creation/stop/kill keep
their existing lifecycle commands. Convenience commands remain available.

The Response time is a signed Session setting (0–10000 ms; `beamaudio call … offset` takes
`automatic`, `automatic-4` (fastest) to `automatic+4` (safest), or milliseconds). Receiving Devices
measure the Response time they actually needed and gossip it; the monitor shows
the average after the setting (`measured: 92 ms average of 2 Devices`).

## Settings and statistics

```sh
beamaudio config set audio_packet_wait_experiment true [--devicename NAME] [--mac]
beamaudio config set windows_system_capture process [--devicename NAME]
beamaudio config set debug true
beamaudio config get audio_packet_wait_experiment [--mac]
beamaudio statistics [--devicename NAME] [--all] [--wait 20s]
```

`config get KEY` prints the value in force on the Device (`null` when nothing
sets it; with `--mac`, the value saved in the Mac app's file). `config set KEY VALUE` changes one setting of the selected Device (default
`AVOIN`) and saves it to that Device's `user.device.config`. `debug`,
`bridge` (`true`/`false`: pass Broadcasts on between this Device's Sessions) and `reach` (0 to 8:
Bridges its own Broadcast may cross) apply at once. Every other KEY goes into the `{runtime,#{}}` map
and applies when the Device next starts (the reply says `restart_required`).
VALUE is `true`/`false`, a number or a string. Key names are not checked against
a list, so a typo creates an unused key. Names without an existing Erlang
atom are stored as binaries. Existing atom keys still work.
`--mac` also edits the Mac app's
`~/Library/Application Support/beam-audio/devices/AVOIN/user.device.config`;
quit the app first, because a running app keeps its settings in memory and
rewrites the file.

On Windows, `windows_system_capture` accepts `process` (the default) or
`cable` (the legacy VB-CABLE route). `process` uses WASAPI process loopback and
does not require VB-CABLE. One on-demand host per Windows logon session launches
each Device's native engine as a separate child, so loopback excludes all local
Beam engines without merging their state. The host accepts same-user launch
requests over a protected local named pipe and exits after five seconds with no
clients or engine children; it is not an installed Windows service. Different
Devices in one Windows logon session share the host but keep separate engine
processes; each Device engine may serve multiple BEAM Sessions. Restart the
Device after changing the setting. Multi-Device behavior should still be
verified on the target Windows version. Select `cable` explicitly if process
loopback is unavailable.

`statistics` prints JSON for every Device of the Session (`--all` is accepted
as in `list`; it changes nothing). With no local Device running it says so and
exits 0: per-Device and total
`packets`, `late`, `missing_frames`, `jumps`, `retry_requests`, `recovered`,
`standby_recovered` and `primary_changes` (secondary-stream switches),
accumulated since each stream began. Devices on older builds report 0 for
`primary_changes`.

A plain CLI Device can set a fixed Response time, publish a choice of
Fast, Automatic or Safe, and follow the Session setting. Automatic changes
require a Device built with the response policy and holding grant or on_air.
Without one the current value stays in force (initially 1500 ms).
Selecting an automatic mode asks the writer to recalculate. Fast filters isolated spikes on each listening Device before
sharing measurements. Compare `clock.offset_policy.slowest_fresh_ms` on
the writer with the Session average `measured_ms`. The slowest fresh mean
drives the target. Fast can lower the setting after ten seconds of sustained
headroom, including with just one listener. Automatic and Safe retain their
two-minute decrease rule. Manual settings stay pinned. Rebuild participating
Erlang runtimes to apply the filter on every listener.

> Design note: commands act on the local Device by default; naming a Device
> (`--devicename`, later `--deviceid`) is meant to target any other Device that
> accepts the request, in the same Session. Today most commands only reach the
> Devices run from this machine's CLI; remote targeting is future work.

## Native stream measurements and interruption checks

Owner-local commands use the generic CLI; no additional observer Device is
needed. `audio_streams` returns bounded native receiver counters, current
primary/backup connection IDs, `source_peer` (the Device serving the current
continuous primary, or null until its connection is known), fixed Response
time, and `arrival` measurements:
`expected_interval_ms`, `mean_interval_ms` (average since the current source began), `jitter_ms`, sample count,
current gap and `overdue_after_ms`. `inputs` lists each provider's connection,
Device ID and advertised upstream path, excluding this receiver. Paths begin
at the origin and end at the provider; they contain at most eight unique IDs.
The system test checks this independence for primary and held providers.
`overdue_packets` counts inferred missing
packets; `standby_recovered` counts packets actually recovered from another
input. Timing is native monotonic time, not CLI subprocess turnaround.

Compare `selected_conn` (requested primary) with `source_conn` (last primary
to advance the stream). A receiver is `fresh` when authenticated media
arrived within two seconds, even if it missed playback or came from a backup.
Check `packets`, `late` and `missing_frames` across two readings to verify
playback progress. `late_share` is the percentage that came late in the last second;
Monitor shows LATE above 50. Each stream retains its last nonempty `last_response`
window with the output lead at collection (`render_lead_ns`). Compare its
`host_ns` with that Device's `packet_worker.host_ns` to check age.
The snapshot's `clock.offset_policy.slowest_fresh_ms` is the highest fresh
listener mean known here, including reports received by the policy writer.
It can be null when no recent reports are available.

### When a primary goes quiet

The route policy lives in [ba_stream_routing.erl](../../Audio/streams/ba_stream_routing.erl).
Native packet recovery continues during all four steps.

1. **Check the route.** If the selected primary still has a standby,
   ask the native engine for the progress of all network primaries on this Device.
2. **Discard stale reports.** Keep the route if it changed or the primary
   delivered new packets. A repair from a backup cannot hide a stalled primary.
3. **Compare gaps.** If another trained stream went quiet within one
   recovery window, allow one extra stall interval and check again. The
   extra wait is capped at 100 ms and ends by 80% of the Response time.
   At 150 ms with low jitter this shifts the decision from 60 to 120 ms
   after the last packet. An isolated stall gets no extra wait.
4. **Promote the standby** if the same primary is still stalled. Resume
   the backup and hold the old path. A disconnected primary skips the wait.

Compare `audio_streams.route_decisions` between samples on the same Device.
`deferred` counts scheduled rechecks, `kept` counts discarded stall reports
and `switched` counts requested promotions. Missing counts are zero.
One gap can count as deferred and then kept. Verify actual delivery with
each speaker's `primary_changes` and `source_since_ns`.

### Inspect or interrupt a stream

```sh
beamaudio call audio_streams listener
beamaudio call device --devicename listener --request '{"method":"interrupt_audio","ssrc":12345,"duration_ms":500}'
```

`interrupt_audio` drops RTP for 1–5000 ms, restoring automatically on the native
clock. By default it selects the current primary and requires an established
backup. Add `"provider":"DEVICE_ID"` to select a particular connected input,
and `"wait":true` to return its dropped-packet count after the interruption ends.
ICE, signalling, clock reports, all other streams
and Devices keep running. `audio_streams` includes the most recent interruption's
start/end, first dropped packet and first recovery from a backup at/after that
sequence, dropped packet count and active flag. These commands are owner-local;
app/web clients cannot invoke them. They do not expose audio payloads or keys.

Run `python3 tests/Audio/control/audio-backup-integration.py` for four CLI Devices at
200 ms. The [failover check](../../../tests/Swarm/control/README.md#audio-failover)
targets the first listener with two validated inputs and checks continuity
on all three. Append `--baseline-only` for cadence assertions without interruptions,
or `--primary-switch-only` for the new sustained-primary case: a 5 s primary
block, up to 4 s to observe a different Device becoming primary while blocked,
then stable selection after the original path returns. Backup retransmissions
alone do not count as primary promotion. The default runs all cases.

Append `--stream-sweep` for ten Devices (one on air, nine listeners) at fixed
200 ms Response time. It gets the list from `beamaudio monitor streams`,
interrupts each still-connected listed link for 60 ms one at a time without a
cooldown, then checks all nine listeners for uninterrupted native playback. Results retain the
stream list, actual drop counts and before/after playback counters.
The script creates isolated local Reception/SNTP fixtures and retains CLI replies
and Device logs under `builds/test-artifacts/audio-backup-*`; it kills only its
own Devices and closes fixtures afterwards.

## System-level recovery configuration and trace chat

Edit the runtime map in the master or this Device's `user.device.config`:

```erlang
{runtime,#{'secondary-switch-fraction' => 0.2}}.
```

The fraction must be between zero and one, inclusive. Restart the Device's
engine (normally stop/start the Device) to load edits. This is system-level
configuration, with no Settings UI control. The default yields a preferred
40 ms gap at 200 ms Response time and 1 s at 5 s Response time. Jitter, actual
playback headroom and native history can constrain the effective threshold.
`audio_streams.arrival.recovery_fraction` and `overdue_after_ms` show what the
engine is using. A value of `0.0` still respects packet cadence/jitter; `1.0`
uses the full Response time before deadline/history guards. The old
`audio_recovery_fraction` config key is replaced; update custom config files.
Faster parallel recovery and packet-size changes remain deferred.

The packet-thread waiting experiment is enabled in the shared master runtime map:
`audio_packet_wait_experiment => true` (loaded at engine start). Set it to `false`
to restore 2 ms polling. Without a configured value the engine still defaults to false.
For received streams its maximum wait is half `Response time * secondary-switch-fraction`:
normally 20 ms at 200 ms Response time. Recovery/probe deadlines shorten it;
pending recovery retains the existing 2 ms checks. A zero fraction retains
2 ms polling. With the experiment enabled, `audio_packet_batch_ms => 20` also
caps receive batching at 20 ms (integer 0–1000; loaded at engine start).
Ordinary RTP packets accumulate in the native queue without waking the packet
thread for each arrival. Their original arrival timestamps are preserved.
Set `audio_packet_batch_ms => 0` to restore immediate arrival wake-ups while
keeping the longer idle wait. Set it with `beamaudio config set audio_packet_batch_ms 20`.

Timing reports, probes, recovery requests, capture callbacks and control wake
immediately. Pending recovery or a wait budget of 2 ms or less disables RTP
batching too; queue pressure also wakes early. Thus 20 ms is a maximum added
processing delay per receiving/forwarding hop, not a minimum Response time.
Delays through relays accumulate. Hardware playback callbacks and packet sizes
are unchanged. Without receivers the thread can wait up to one second, interrupted
by capture, network traffic, control or the reporter. This does not change radio
power settings or coalesce network-driver wake-ups.

`audio_streams.packet_worker` and the measurement process's `audio.packet_worker`
contain cumulative `turns`, `timeouts`, `signalled`, `wait_ms`, `work_ms`, maximum
wait/timeout overshoot, current `wait_limit_ms`, host timestamp and notification
counts by `network`, `capture` and `control`. Notification counts include coalesced
signals; they are not wake-up counts. Compare snapshots to obtain rates. Intentional
waiting is excluded from the engine's stall counter; timeout overshoot still counts.
Batch diagnostics include `batch_ms`, wire `media_packets`, `media_batches`,
`max_batch_packets`, total/mean/max media queue time and `network_queue` state
(`batching`, `deferred_media`, pressure wakes and dropped packets). Counts include
duplicate/rejected wire media; playback correctness remains separate. Queue
times include scheduling/processing delays and can exceed the requested wait.
Use `python3 tests/Audio/control/audio-backup-integration.py --packet-wait-experiment`
to test recovery with 20 ms batching enabled (also supports `--stream-sweep`).
`--packet-batch-ms 0 --baseline-only --packet-wait-experiment` measures the
immediate-arrival baseline. Engine wake-ups are measurable; battery savings
require separate device measurements.

A Device checks for audio problems every 15 seconds while its `debug` setting is
on (default off, so large Sessions carry no diagnostic traffic). The chat's
**Show debug messages** switch is that setting, saved in the Device's
`user.device.config`; CLI Devices use `beamaudio call device --request
'{"method":"debug","enabled":true}'` (without `enabled` it reports the value).
Healthy intervals produce no chat or neighbour report. Normal clock slews,
successful starts and recovery confirmations alone stay local. New audio
errors, feed drops, suspected stalls, packet gaps and trace overflow trigger
a Session-wide summary. The opt-in recorder retains detailed events.
The ordinary `snapshot`
Device API includes these entries in `messages`; they have `level: "debug"`,
`trace_level: "trace"` and structured `trace` fields. Existing CLI monitors can
also display/log them. Structured fields include reason, stage, observed versus
suspected confidence, count, Session microseconds (also formatted as UTC in the
text), native host timestamp where available, stream ID, position and detail.
Counts can cover a reporting interval; the timestamp/position identify the last
recorded incident. Coalesced summaries retain a first-report timestamp too.

This distinguishes clock corrections and response/lifecycle changes from
missing playback, late packets, recovery expiry, decoder rejection, capture
issues and execution stalls. A recovery receipt is not a guarantee of audible
success; separate late/missing-frame events establish the playback outcome.
Engine/callback/capture watchdogs report suspicions, not a proven hardware cause.
Repeated incidents are coalesced, a bounded queue limits publication bursts,
and overflow is reported. Old participants need updated runtimes to understand
trace records. The system cannot identify an upstream-recording defect or every
physical-speaker problem; a frozen Device can report only after it resumes,
although responsive runtime/watchdog components can report their observations.

For the targeted CLI checks:

```sh
python3 tests/Audio/control/audio-backup-integration.py
python3 tests/Audio/control/audio-backup-integration.py --response-ms 5000 --primary-switch-only
python3 tests/Audio/control/audio-backup-integration.py --baseline-only --recovery-fraction 0.3
```

The checks assert the configured fraction/effective threshold and verify that
another real Device receives the monitored receiver's trace incidents in debug
chat. Long-response checks wait past the delayed playback interval before
asserting that no audio was missed.

## Two Devices, no UI

```sh
beamaudio new test1 --createsession --enable speaker
session=$(beamaudio get session test1)
invitation=$(beamaudio get invitation test1)
beamaudio new test2 join "$invitation" enable broadcast
beamaudio wait audio-flowing test1,test2 --timeout 120s
beamaudio inspect test1
beamaudio inspect session "$session"
beamaudio stop all --yes
```

Play some ordinary system audio while checking broadcast. `speaker` receives
and plays eligible remote Sources; `mic` captures/publishes the microphone;
`broadcast` captures/publishes default system output. Only explicitly listed
capabilities are enabled on a new identity. For an existing identity, omitting
`--enable` restores its saved capability settings; explicit `--enable` replaces
those settings as one history edit. An idle Device opens no hardware until work
in a Session is eligible. You can
start an idle Device by omitting both Session flags. Use `--reception ws://127.0.0.1:PORT/reception`
when deliberately using a local Reception; otherwise the existing shared Reception is used.
The Session ID identifies the Session. Its invitation grants admission.

Mic permission is requested by the native binding when capture actually starts,
with a usage description embedded in the CLI helper. System capture also needs
macOS System Audio Recording permission. Permission attribution may appear under
the launching terminal/helper. Denial is an error; retry by toggling after fixing
permission. None of these prompts or actual audio paths was run by the agent.

To change consent on an existing Device:

```sh
beamaudio set test2 enable mic
beamaudio set test2 disable mic,broadcast
```

Forget a Session on one Device using the same operation as the app:

```sh
beamaudio forget SESSION_ID test2
```

This removes its local Session entry, return link and cached privileges, and
disconnects it if still joined. Other Devices keep their own Session state.
Stopping/restarting the Device preserves its identity and keeps that Session
forgotten; explicitly joining its invitation remembers it again.

The same configured BEAM Audio playback-helper executable is excluded from system
capture across local CLI VMs, including helpers started later, to avoid electronic
feedback. This has been compiled, not checked with actual sound. Microphone to
speaker acoustic feedback still requires appropriate hardware setup/headphones.
A different playback implementation/path is not automatically excluded.

## Reproduce the gossip comparisons

From the core checkout with the CLI and local Reception fixture built on macOS,
run the following opt-in checks.

```sh
python3 tests/Swarm/control/gossip-load.py --devices 50 --seconds 30
python3 tests/Swarm/control/gossip-load.py --devices 50 --seconds 30 --debug-off
python3 tests/Swarm/control/gossip-load.py --devices 50 --seconds 45 --forwarding
python3 tests/Swarm/control/gossip-load.py --devices 50 --seconds 45 --latency
BA_GOSSIP_NODES=10000 rebar3 eunit --module=swarm_gossip_server_tests
```

Each Python command runs the current CLI in one isolated Session with local
Reception, a Monitor included in the count and neighbour target four.
No historical checkout or patched test module is needed. The first records
quiet traffic with debug on. The debug-off run adds loss and replacement of
a well-connected peer after the quiet window. All final histories must
contain the messages before loss, after loss and after replacement once each.

Forwarding sends 70 ordinary short lines concurrently. Compare measured
publication and forward copies with a hypothetical flood on the initial
graph (sum of degrees minus one per receiver, per message). This estimate
excludes greetings, repair and changes to the graph. Use network.send
for actual envelope bytes. Latency sends 100 lines sequentially with
the current chat policy. Override either count with `--messages N`.
For these modes `--seconds` is the grace period after the last send.

The printed directory under builds/test-artifacts contains MODE.json.
For both message modes, MODE-summary.json reports time from publication to
the first accepted copy on 50%, 95% and 100% of other Devices, rounded up.
All Devices share the host clock. Duplicates are separate. Missing deliveries
fail the check. Run `python3 tests/Swarm/control/gossip_latency.py DIRECTORY` to
reanalyze a new latency.json. Historical priority comparisons used a
different event format.

The last command runs a lightweight single-VM simulation inside the gossip suite.
It passes signed records through the gossip callbacks on a four-link ring
with shortcuts. BA_GOSSIP_NODES controls the simulated size (default 1,000).
It checks forwarding and coverage with all links up and with one link removed
at the publisher, without running a VM per Device.

## Many Devices: `beamaudio devices COUNT`

```sh
export BA_CLI_HOME=/tmp/ba-test-devices   # fresh identities and Sessions for a test run
beamaudio new owner --createsession --reception ws://127.0.0.1:PORT/reception
beamaudio devices 100 --devicename owner --reception ws://127.0.0.1:PORT/reception
beamaudio devices 20 --devicename owner   # stops device-100 down to device-21
beamaudio devices 0                       # stops them all
beamaudio kill                            # kill all local CLI Devices
```

`devices COUNT` keeps `device-1` to `device-COUNT` (`--prefix NAME` for
`NAME-1`…) running in the Session of one local Device: the running Monitor
(`ba-monitor-…`), or the Device `--devicename` names. It starts the missing ones
at once with that Device's invitation and waits until all are admitted, and it
stops the ones numbered above COUNT, highest first. The same COUNT again changes
nothing. `--enable` and `--reception` are passed to each new Device as in
`new device`; `--timeout` bounds the whole wait. It prints which Devices it
started and stopped. A Device that stopped on its own keeps its process record
and counts as running; `stop device --devicename device-7` reports it.

## Wait and inspect

Commands return while the Devices continue running. `new` waits for admission
(or just the endpoint for an idle Device); `--wait ready` additionally waits for
its own clock/capture prerequisites. This cannot wait for a peer that a subsequent
command has yet to create. Clock acquisition uses the production default window,
including the follower's normal 20 × 5-second samples; no test clock is silently
selected for real CLI use.

`wait device --until endpoint|admitted|ready|audio-flowing` supports comma-separated
names. `ready` does not require a future Source for a speaker-only Device.
`audio-flowing` requires fresh progress on every enabled capability across four
poll intervals; on a speaker, packets reaching the native engine for a playing
subscription. Digital silence
can satisfy streaming; counters never establish audible sound or physical
speaker alignment. Readiness and progress predicates live in `ba_audio_api`,
shared with app bridges. Polling limits query load; it does not replace readiness
with a guessed pause. Timeouts return nonzero status and bounded membership,
Reception, clock, capability/error and progress details. A single local request is
bounded separately, so a busy/unresponsive endpoint can extend a short wait.

Inspection is JSON; scalar `get` emits only its value (`--json` encodes it).
Errors/logs go to stderr or the per-Device `runtime.log`. Invites are returned
only by the explicit credential command, not ordinary inspection. To read a
remote participant's scoped capabilities through a local Device:

```sh
beamaudio inspect --deviceid PUBLIC_DEVICE_ID
```

Use a full Device ID or an unambiguous prefix of a known ID. With one local
CLI Device, `inspect` selects it automatically. Use `--devicename` when
several local Devices are available.

Session inspection returns available authorized local views, not a global lookup;
use `--devicename` to select one. A Session ID alone grants no access. There is no
remote shell/eval, arbitrary OTP RPC or Distributed Erlang control channel.

## Groups: one command for many Devices

A group is a local name for a remote control Session's invitation link. `join`,
`leave`, `config set`, `set device` and `call device` take `--group NAME` and
then reach every Device in that Session, the sender included, instead of the
selected one. Nothing is listed or answered; a Device that is away misses it,
and of several commands sent close together it may get only the latest.

```bash
beamaudio group --from <link>                      # save it as "remote"
beamaudio join --link <link> --group remote        # everyone joins, leaving other Sessions
beamaudio leave --group remote                     # everyone leaves all but the remote control Session
beamaudio config set debug true --group remote
beamaudio set device --disable speaker --group remote
```

The sender needs the right to give rights in that Session. Each Device must have
[accepted remote control](../../../docs/PROGRESS.md) when it joined it.

## Job Sessions

A Device with `grant` can make a temporary Session for work shared among a few
Devices of the one it is in ([plan](../../../docs/PLAN.md#cheap-sessions-manager-built)):

```sh
printf '{"method":"start_job","workers":6}' | beamaudio call device --devicename A
printf '{"method":"jobs"}' | beamaudio call device --devicename A
printf '{"method":"end_job","job":"ID"}' | beamaudio call device --devicename A
```

It invites up to 16 Devices it is linked to or knows a way to, each directly;
each joins in a hidden tab if the inviter holds `grant`, and a loaded Device says
nothing, so another is asked. Members leave and forget the job when it ends, or
30 s after the asker stops renewing it.

`start_job` also takes `task` and `settings`, the objective every member receives
as it joins; `jobs` shows the task and how many members are present.

The one task is `graph`: each member watches its share of the Session's Devices,
at most 50, every `interval_ms` of the settings (10 s by default), and
`job_graphs` on the asker fetches what they hold, `limit` graphs at most. It
answers within 3 s with what has arrived.

```bash
beamaudio call device --devicename NAME --request '{"method":"start_job","workers":3,"task":"graph"}'
```

```bash
beamaudio call device --devicename NAME --request '{"method":"job_graphs","job":"ID"}'
```

A job is a bare [swarm](../../../docs/SESSIONS.md): no name, audio, clock or
chat, and its links are set up through the Session it was made from.

A job is a **system Session**: it is listed in no UI or saved list, and its
invitation carries an expiry at most 30 minutes ahead that cannot be edited
without naming another Session. A person cannot join one by pasting its link. A
member that restarts returns to the job if it is still alive.

Everything a job writes on a Device is in that job's own folder, which is removed
when the job closes there, or at the next start if the Device was stopped.
`tests/Swarm/control/job-session-measure.py` measures the time and gossip a job
costs.

## Stop Session audio

With the on_air privilege, run
`beamaudio call device --devicename NAME --request '{"method":"silence","target":"all"}'`.
Targets are `all`, `microphones` and `broadcasts`. A successful local request
does not confirm delivery to every Device. Restart sources manually.

## Live Session monitor

The monitor does not archive Session chat. Existing chat logs are left untouched.

A silent Inspector can show On air from a recent broadcast announcement
or a broadcaster's running status in Monitor replies. This indicates an
active source. Check speaker meters separately for playback.

Unexpected exceptions caught by the foreground CLI now go to OTP Logger on
stderr, with an exception tag and source locations. They are separate from the
background Device's `runtime.log`; private exception terms/arguments are omitted.
The AVOIN launcher runs `avoin monitor`: its Device stops when the
monitor ends for any reason, also when the console or terminal window is closed.
Restart the launcher to start it again.

To collect available Session graph reports as JSON and exit:

```sh
beamaudio monitor streams                                  # flat JSON stream list, then exit
beamaudio monitor streams sender --wait 2s      # collect through an existing Device
beamaudio graph > graph.json                 # the running Monitor, or --devicename
beamaudio graph --wait 5 > graph.json         # collect for five seconds, return available reports
beamaudio graph --until playing --wait 60s --expect 17
beamaudio graph --watch --expect 205 --wait 30s > graph.json
```

`--streams` projects the Session graph into rows containing `provider`,
`receiver` (Device IDs) and `ssrc` (audio stream ID). Only open links are listed;
backup links are included and duplicate connection attempts are collapsed.

The Device gossips one graph notice. Reports carry names, neighbours, paths,
audio counters and clock information. No separate name discovery runs.
Older reports without names use Device IDs. The graph can include links to
Devices that did not report. An isolated Device that stays silent may be
entirely unknown. Without `--until`, collection waits the
full `--wait` duration (default 10 s, maximum 120 s), then returns what arrived,
even if coverage is incomplete. A bare number means seconds; `500ms` also works.
With `--expect`, a one-shot or watched graph still prints the data but exits
1 if incomplete. Count the collecting Device once, e.g. 200 cloud Devices,
four home Devices and a separate Inspector make 205. Without an explicit
count a one-shot graph remains best effort. A watch waits for coverage or
its deadline. `coverage.complete` checks received reports against known IDs
and the requested count. A count cannot verify identities of undiscovered
Devices, simultaneous sampling or playback. `missing_count` includes the
shortfall even before IDs are discovered. `missing` lists known missing IDs.
`without_speaker_counters` includes audio-less observers and Devices with
unavailable counters. `active_without_speaker_meter` lists reporting Devices
with speaker streams but no fresh output peak at report time. A missing
meter is unknown, even when all reports arrived.
`coverage.silent` says, for each missing Device,
how many seconds ago this Device last heard its connection
(`connection_s`) and a message it signed (`messages_s`); null means never. A
fresh connection with old messages: the Device runs but does not answer.

Each reporting Device's `build` holds the `version` of its code (commit, `+`
when files were changed, build time in UTC) and `started_s`, when it started
(Unix time). The Monitor prints the builds, one line each when they differ.

Every Device maintains its own ready local graph in one supervised process.
A publication updates its own fields; unrelated sections are untouched. The
graph has no rebuild or sampling timer. Clock changes and bounded native pushes
update it directly; the gossip owner pushes transport counters once a second.
Collection receives a stored copy without asking operational owners to sample.
Each one-shot collection starts with empty remote report state.
`at_us` marks the latest update to the local connection fields.

Only the request floods. Replies travel back to the requesting Device along the
request's first-arrival route; they are neither broadcast nor retained. A broken
return route leaves a missing report until a fresh request. This collection
schema requires updated runtimes on all participating Devices.

For a renewable Watch, run `beamaudio graph --watch --wait 30s`.
The CLI reads the latest report per Device once a second, requesting a
5-second reporting interval and a 10-second lease. It prints one graph and
exits when `coverage.missing` is empty (0) or the wait expires with missing
reports (1). The default wait is 30 seconds. Coverage reflects known Devices.
A Watch cannot establish that an unknown or disconnected group is absent.

Each `graph.devices[ID].gossip_transport` contains cumulative `sent`, `received`,
`sent_bytes`, `received_bytes`, `send_errors` and `started_at_ms` (reset on gossip
restart). `graph.stats` totals `gossip_sent` and `gossip_received`, with
`gossip_reporting_devices` identifying counter coverage. Counts include envelope
forwarding, duplicates and rejected arrivals, excluding ICE/STUN and native
media. Sent means accepted by transport, not acknowledged delivery. Snapshots
are asynchronous and precede their own reply sends; totals are not an atomic
network-wide interval measurement. The terminal Monitor also shows sent/received
alongside its existing unique-record count.

With `--until joined|settled|playing|silent` it collects again until that
condition holds (exit 0) or `--wait` passes (exit 1), and prints the last graph
with `checks`, each naming the Devices that fail it (conditions:
`tests/Swarm/control/README.md`, Session load). `--expect` is the number of Devices,
the Monitor included. With `--until`, `--wait` defaults to 120 s and each
collection retains its existing neighbour-completion/10-second bound.

For tests and labs, a Monitor can start a new Session itself, and a Device can
go on air:

```sh
beamaudio monitor --createsession --reception ws://127.0.0.1:PORT/reception
beamaudio devices 16 --enable speaker
beamaudio air on device-16    # the Monitor grants on_air
beamaudio air off device-16
```

`monitor --createsession` starts an audio-less Monitor Device (`ba-monitor-…`)
that creates the Session, prints its name and Session, and exits; the Device
keeps running, and `devices`, `control` and `monitor --output graph` find it.
`control --onair true` gets `on_air` from the Monitor if needed, switches the
broadcast on and returns once a stream to a neighbour is open; `false`
switches it off. `--timeout` bounds each.

To monitor an existing local Device directly, including while idle:

```sh
beamaudio monitor
beamaudio monitor Kitchen
```

Without a name it follows the default Device when that is running. The monitor attaches to that Device's existing API,
creates no observer or Session, and follows its current Create/Join/Leave state.
Idle Devices appear as idle; absence of an audio Handler is not shown as playback.
The monitor does not change that Device's audio consent. The Device
stops when this monitor ends, however it ends: the
monitor keeps a connection open to it, and the Device stops once that closes,
as it does when the console window is closed. `--once`, `--streams` and
`--output graph` stop nothing. When the default
Device is not running, or with `--invitation-file`, the independent-observer
workflow below is used.

```sh
beamaudio monitor
```

The monitor remembers its last Session by default in owner-only `monitor.json`
under `BA_CLI_HOME` (the normal Device-state directory when unset). Monitoring
with `--devicename` remembers that Device's current invitation when available;
`--invitation-file PATH` selects and remembers another Session. Next time,
`beamaudio monitor` selects the remembered Session even if its CLI
Device was stopped. The Device restores its saved participation through the
same startup as `beamaudio new device`. A new Device uses the selected
invitation to join. No audio is enabled. An ended or unavailable Session is reported
as such; the monitor never creates a replacement.

Use `--no-user-state` to skip remembered monitor selection and automatic
observer discovery for this invocation. Supply `--invitation-file PATH` or
`--devicename NAME` explicitly; the previous selection is not overwritten.
This switch does not reset the explicitly selected Device's identity, saved
consent or configuration. Set a separate `BA_CLI_HOME` for fully isolated Devices.

When no Session has been remembered, the legacy default invitation file is
`builds/Audio/private/monitor-invitation.txt`, private
mode 0600 under an ignored mode-0700 directory. Invitations are forwardable: the same valid link can admit multiple Devices
and the monitor into the live Session. Time expiry is currently disabled, including
for old signed links. Using a link does not consume it. You can instead supply `--invitation-file PATH`. Do not commit invitation
files. The monitor verifies the ticket and uses an independent named
`ba-monitor-SESSION_ID` identity. It never creates a Session as a fallback.

The observer joins as an ordinary audio-disabled Device. Each Monitor refresh
requests fresh capabilities and a fresh graph. Each Device answers once per
request; the collector builds a new map and does not merge reports from earlier
refreshes. Monitor rows list current responders only. The terminal shows up to
16 other Devices; its JSON graph includes all reports received in that collection.
Known neighbours that did not answer can appear as missing graph readings,
not as responding Devices. There is no retained report subscription.

Startup prints a connecting message immediately, then admission progress or an
explicit failure. If the saved Owner is offline, keep it online; if that Session
ended or was replaced, supply a valid invitation for the current Session.
A saved invitation cannot discover or resurrect a different Session.

Working neighbours require connected control paths. A reconnecting path frees
its slot immediately so discovery can find replacements, and counts again
after ICE connects. Stuck setup/reconnection attempts expire after 12 seconds;
existing ICE keepalives detect silent connected peers. Losing a path does not
Forget the Device or remove its privileges. These local changes reach the
Session graph in its next fresh collection.

A failed path is logged in the Device's `runtime.log` as `Direct path setup to
ID: {...}`, with an `ice` summary: candidate types per side (`host`, `srflx`,
`relay`), pair states and check counts. A first attempt normally gathers without TURN.
On retries check for `invalid_turn_server` (DNS), missing credentials and
allocation failures. Unanswered checks alone cannot identify the failing end. A Device read that fails prints its
`reason` (for example `econnrefused` while the runtime is busy).

To test the TURN relay, start a Device that uses relays only for its neighbour
paths (audio paths are unchanged):

```sh
scripts/cli/beamaudio monitor --relay-only --invitation-file /private/path/session-link.txt
```

`new device --relay-only` does the same for any CLI Device. The switch applies
when the command starts the Device; stop a running one first.

The monitor shows the local Device at the top, then each open Session,
its Response time, and whether it is
**Empty** (grey), **Quiet** (grey), or **On air** (red). The selected Device
reports On air when it sees a broadcast, Quiet when it has a connected
neighbour but sees no broadcast, and Empty when it has neither. Each Device takes one line with its name, status, ID, mic,
speaker and on-air state under aligned headings. Red is
sound everyone gets (Mic, On air), and errors. Green is sound the Device gets
(Speaker). Grey is no activity: off, ready, or playing silence.
Amber shows errors and waiting states. Errors can add a line. Symbols after a
Device name show its Session privileges. `+` means grant, `♪` means permission to go on air,
and `⊘` means permission to ban. The local header uses the first available Session.
Use `--details` to show the
Device's signing ID prefix and latest reported delay when space allows. The delay
comes from the Device's latest audio timing report.

The `more info` link opens `monitor-snapshot.json` in the Device's private
state directory. In Apple Terminal, Command-double-click the displayed file
URL. In VS Code, Command-click the link. Each refresh replaces the file with
the latest readings, including full Device IDs. `--json` also emits the first
Session in its existing format and adds a `sessions` array for multiple
Sessions. Colours can be disabled with `NO_COLOR=1`.

Each Device reports its current meters in collected graphs. Meter history is read separately on demand. Peak levels appear in dBFS in the
Mic, Speaker, and On air columns when they fit. The Needs column is the Response
time a Device needs: from capture at the source to the earliest it could play it,
network, buffering and its speakers included. Each Device sends its own figure in the
graph it answers with; one on an older build shows it only when its delay report
reached this Device (see [Session time](../../../docs/DESIGN.md)). In every column a dash means there is
no reading and a tilde marks an old one. Use `--metrics` to include detailed local diagnostics.
Use `beamaudio inspect device --deviceid ID` for detailed remote diagnostics
under the Device's Inspect policy.

Below the Device table, a blank line separates the four latest new signed
gossip records the Inspector received, oldest to newest. Repeated deliveries,
older revisions and locally sent records stay out of the feed. Chat shows its
text and control gossip shows its topic. Above the four lines, the Monitor
counts new records since the local gossip process started, new records in
the preceding second at refresh time, and incoming gossip it rejected.
The Monitor receives connection
readings across the Session and shows the number of reports and missing
readings alongside gossip links, audio streams, and shortest-path ranges in
Devices. The JSON snapshot includes both Session graphs. Devices along the
gossip path need the updated runtime to participate in graph collection.

```sh
beamaudio monitor test1 --metrics --once --json
```

Names in Quiescence replies come from the Devices. Contact labels or short IDs
identify Devices that do not answer. A CLI observer displays **CLI Mac** (or CLI
plus its platform). A short ID distinguishes duplicate names.

The continuous monitor collects for up to five seconds, then pauses five
seconds before the next collection by default (`--interval` sets that pause in
milliseconds). Collections from that monitor do not overlap. Its messages/second
display uses the actual time between frames. Use `--json` for JSON frames or
`--once` for one collection. Ctrl-C closes the view and stops its requests; the
background observer stays connected. A later invocation collects a fresh view.
Its saved invitation and identity are independent of diagnostic reports.

The console header shows the Session's shared Response time in milliseconds,
marked "not ready" while the policy is not ready, or N/A when unavailable.
JSON carries the same value under `clock.offset_policy.offset_ms`, readiness
under `clock.offset_policy.ready` and the measured average under
`clock.offset_policy.measured_ms`, with the age-weighted Session sample count in
`clock.offset_policy.measurement_count`. New Sessions default to 1,500 ms; existing
Session values are retained. This display does not require `--metrics`.
`stop device --devicename ba-monitor-SESSION_ID`
leaves the Session; `stop device --all --yes` includes managed observers.

Meters describe samples at a stage of the audio path. Use `meter_age_ms` and
`meter_stage` with `peak_db` and `rms_db` to judge freshness and where the level
was measured. Transport counters and meters cannot confirm audible playback
or physical speaker alignment.

In the Monitor, Speaker is the level the Device gives its OS, Vol the output's own
volume knob and Output the level after it. The Session's volume is already in
the Speaker level. Output is `unknown` on iPhones, which tell only the
percentage, and on a virtual sound card, whose driver may ignore the knob (its
mute is left out too). It is `-` when nothing was reported. It is not measured loudness:
speakers and OS sound enhancements differ. Narrow terminals leave both out.

## Join timing and connected neighbours

```sh
beamaudio graph --watch --expect 205 --wait 30s > graph.json
jq '{coverage, summary: .join_graph.summary}' graph.json
jq '.join_graph.observations[] | select(.count < .target)' graph.json
beamaudio inspect joins --deviceid ABCD > joins.jsonl
beamaudio inspect joins --devicename Kitchen
jq -s '[.[].join_graph.observations[]] | sort_by(.seq)' joins.jsonl
```

For incremental reads, pair `--after-seq N` with `--history-id HEX`, using the
highest event sequence and history ID from a completed download. Only newer
join events are returned. Both options are specific to `inspect joins`.
A history ID mismatch returns retained history from the new generation, with
`after_seq` set to zero. `retention_boundary` warns that the supplied cursor is
older than retained records. Join sequences span Sessions, so this boundary
alone does not prove that records for this Session were lost. Never advance
a cursor after an incomplete export. Reports use this automatically when the
provider advertises cursor support through its `after_seq` reply field.


The graph carries the latest join observation per reporting Device. Check
`coverage.missing`, `missing_count` and `without_join_timing` first. The last
list includes older Devices that reported without join measurements. A
missing Device contributes no timing. No extra collection runs in the
background. The latest values use the existing timestamped measurements
in graph reports. History travels only on request.

Inspect returns one JSON line per page of up to 48 events, newest pages
first. The local read covers all Sessions on that Device. A remote read
covers only the shared Session under its diagnostic access policy. Each
attempt starts at a validated create, join or automatic restore, before
starting its runtime. The timer excludes invitation entry and tab creation.
Inspect includes connected neighbour changes, leaves, disconnects, failed
starts, ended Sessions and unexpected runtime or join owner exits. A
terminal observation sets the count to zero. The last 10,000 events on
the Device roll in memory across Session closures. Check `rolled` for
eviction and `more` for pagination. A Device runtime restart loses this
history. An observer cannot recover a crashed machine's memory.

Both forms return `join_graph` with `observations` and a `summary`.
Correlate by `session`, `device`, `started_ms` and `attempt`. Within an
attempt, `seq` orders observations. `at_ms` is the event's Unix time in
milliseconds, not the collector's receive time. Compare it with level
history for that Device and Session, accounting for clock uncertainty.
`elapsed_ms`, `half_ms` and `full_ms` use the Device's monotonic clock.
The first crossings of 50% and 100% of the configured target persist
through later losses. Only accepted neighbours with working paths count.
A target of seven means four and seven, even in a smaller Session.
An unreached milestone is null. A falling count does not reset a timer.

Use `swarm_join_metrics:graph/1` with observations or whole join graphs.
It keeps overlapping observations once, then uses the latest observation
per attempt for the summary. Each page summarises only its own contents.
Combine the graphs before calculating totals across pages. Timing summaries
give count, missing, sum, mean and maximum. Missing milestones contribute
no duration. Compare `at_target` with `attempts` for live coverage.

## Stream decisions and playback continuity

```sh
beamaudio inspect streams --devicename Kitchen
beamaudio inspect streams --deviceid ABCD > decisions.jsonl
jq -s '[.[].decision_graph.observations[]] | sort_by(.seq)[] | select(.action == "wait" or .action == "promote" or .action == "source_selected")' decisions.jsonl
```

This is an on-demand Inspect read through the selected Session. The current
topology stays in `beamaudio graph`. A separate supervised process keeps
10,000 recent events per running Session in memory, including across a
stream host or audio restart. Leaving the Session discards them. Event
recording uses existing local signals and native counter pushes. It adds
no periodic Session traffic. Rebuild both the runtime and native engine
for playback evidence. Allow the next counter report to arrive before
exporting. A new read can resolve a previously unknown observation.

Each JSON line carries up to 20 events, newest pages first. Check exit
status, `rolled` (older events evicted) and final `more: false`. Each
`decision_graph` has the same `observations` and `summary` structure as a
join graph. Call `ba_stream_metrics:graph/1` on observations or decision
graphs to merge pages and Devices. The shared reducer deduplicates by
Session, Device, history ID and sequence. Page summaries cover just that
page. Merge before adding counters. The summary counts each sampled
window once per stream, even if several actions occurred in that window.

Follow `at_ms` (Device UTC), `session` and `device` across exports. Use
`seq` for local order, `details.incarnation` for a publication,
`details.attempt` for an opening handshake, and `details.ssrc` and
`details.conn` for a receiver and input. Fields depend on what was known
at the decision. Peer IDs and numbers are retained without ICE details,
keys, audio or message bodies.

- `action`, `reason` and `details` distinguish discovery, selection, admission,
  refusals, listener retries, output requests and route loss. Opening a
  transport or requesting play does not establish that playback began.
- A shared stall can produce `wait` before `switch`. Compare the gap,
  adaptive stall threshold, other stream, grace and deadline. `promote`
  is a routing action. `source_selected` records a native source event.
  A duplicate-run hold includes the number and span of consecutive copies,
  required count and time window. A probe or retry records why it resumed.
- `playback` compares the adjacent counter reports bracketing the decision
  on the same engine, receiver and SSRC. `missing_frames` means the native
  playback ring supplied silence for absent frames. `timing_jump` can include
  a crossfade. `callbacks_stalled` means no output callbacks advanced.
  `callback_gap` flags a render interval above twice the rounded-up mean.
- `continuous` is an estimate. Callbacks advanced, the previous run was
  active, the run grew by at least 90% of the native interval, no frames
  were missing, no timing jump occurred and the callback gap check passed.
  `unknown` includes missing counters, a changed receiver or engine,
  intervals over 2.5 seconds and actions without a known SSRC. Inspect
  `from_ms`, `to_ms`, counter deltas and limits before drawing conclusions.
  These windows do not prove physical audibility or isolate the cause of
  a gap.
- An action `playback` is no decision: such rows measure every received stream
  all the time, from the same counter reports. `at_ms` is where the row starts.
  Windows with the same status and volume grow one row, up to a minute
  (ten seconds when disturbed), so a later read can show the newest row longer.
  `details.volume_pct` is the Session's volume (where the last volume key pressed put it), which the receiver
  applies squared. The summary keeps them apart from decisions, in
  `playback_ms` by status, `playback_missing_frames` and `playback_late`.

- Calibration and clock events are in the same log, with `details` in microseconds:
  `calibration` (started, with `clock_us` and `clock_from`: how far the clock that music follows
  is from this Device's own; speaker_only, finished, failed), `calibration_correction`
  (applied with `before_us` and `after_us`, and `min_us` to `max_us` when only a range is known;
  or not_solved), `calibration_volume` and `volume_request`, and `clock_sync` or
  `clock_sync_failed` for each reading of UTC.

### How well the clocks agree

```sh
beamaudio measure clock_sync
```

`measure clock_sync` shows each Device's own latest reading of UTC: its source,
the error that source allows, the last change and what is still being corrected.
It does not compare two Devices, and there is nothing to apply: clocks correct
themselves all the time.

### Speakers and microphones

```sh
beamaudio speaker
beamaudio microphone --select /Kitchen/
beamaudio speaker --json
```

One row per channel for every Device in the Session, in the same form for both:
state, volume, level, measured level and offset, applied offset, the delay the
operating system reports, and location. `-` (`null` in JSON) means unknown.
Nothing is opened or played to make the list.

- The first speaker of a Device is the one it plays on; the first microphone is
  the one it would record. Only those have a level and an applied offset.
- Offsets are in ms, positive when the output plays earlier to make up for its
  delay. The measured level is relative to the middle Device of the latest round.
- Last rounds: how many calibration values this Device keeps for the speaker, up
  to 10, and their range. `--json` has each one as `[time, ms, round]`, newest
  first. A value is relative to the Devices of its round, so compare speakers
  measured in the same round. They stay when a Session is forgotten.
- `speaker_id` in `--json` is the same for one Bluetooth speaker on every Mac and
  iPhone. It is a hash; the speaker's address is not told. `null` elsewhere.
- Delay (OS) is an estimate, not a measurement, and is compensated already.
- No microphone offset or location is measured yet.

A Device with an older build, or whose Inspect setting refuses, is listed as not
answering. `--devicename` picks the Device that asks; `--select` filters by name.

## Inspect level history

Use an updated local runtime and target. Strict permits diagnostics, Device
state and level history, while log downloads still require approval.
Custom Inspect policy applies to all these reads.

```sh
beamaudio inspect levels --devicename Kitchen
beamaudio inspect levels --deviceid ABCD > levels.jsonl
beamaudio inspect levels --deviceid ABCD --from-ms 1798065600000 --to-ms 1798065660000 > range.jsonl
jq -c '.session as $s | .device as $d | .samples[] | .at_ms as $t | .levels | to_entries[] | {session:$s,device:$d,at_ms:$t,source:.key} + .value' range.jsonl > meters.jsonl
```

Omit the Device ID to inspect the local origin. A remote ID can be a unique
hex prefix. Bounds are inclusive Unix milliseconds, defaulting to the last
minute. The CLI streams one JSON line per page of up to 48 samples, in time
order. Check exit status and final `more: false` before using the export.
`history_id` changes on observer restart. `oldest_ms`, `latest_ms`, `dropped`
and `truncated` describe retention and whether rollover cut into a requested
page. Missing earlier history before startup cannot be reconstructed.

Each Session observer keeps its last 96,000 native replies in memory only.
The engine is read four times a second and the history keeps one row every ten
seconds, holding the worst of those readings, while it responds. A Device that knows of
nothing wrong records none: it holds the last minute aside and writes it only
after a fault of its own or a neighbour's flag ([reporting](../../../docs/REPORTING.md#each-device-sets-its-own-pace)). No audio samples, periodic uploads or disk writes. Each row gives the Device's
UTC observation time and available speaker, broadcast and microphone meters.
`timing` holds the Device's own
`delay_ms`, the mean playback delay it last measured (absent when not fresh),
and `response_ms`, the Response time in force. Rows from older builds have no
`timing`. Readers skip or pass on measurements they do not know, in histories
and graph reports alike; builds before 2026-12-25 reject them instead.
Peak and RMS are dBFS. Speaker `mix_gain_cdb` and `limit_cdb`, when available, are
hundredths of a dB. The latter is the deepest limiter reduction since the
previous native read. `volume_pct`, `muted` (0 or 1) and `volume_cdb`
(hundredths of a dB) describe the output's own volume knob, read once a second.
The OS applies it after the meter: output level = `peak_db` + `volume_cdb`/100.
iOS does not tell decibels. `output_ms` is the delay from the engine to the
speaker as the system reports it, part of `delay_ms`. `endpoint_peak_db`
(Windows) is the peak of everything all programs play on that output, also
before the knob: clearly above `peak_db`, something else plays there too.
Each page's `outputs` lists the output in use and its changes: `name`, `kind`
and, on Windows, `enhancements` (1 when allowed) and the `effects` that are on.
A missing key is unknown; an empty `effects` list means none. The kind `virtual`
is a sound card without hardware: it has no `volume_cdb`, so its output level is
unknown.

`queues` tells how many records waited on each gossip lane (`device`, `chat`,
`session`, `stream`, `graph`, `playback`) and at `swarm_membership` (`session_process`). About once
a second `machine` tells how busy the Device was. Shares are of the whole machine,
all processors together; a missing key is unknown.

| Key | Meaning |
|---|---|
| `cpu_pct`, `memory_pct` | processors and memory in use by all programs |
| `engine_cpu_pct`, `engine_mb` | the audio engine's part |
| `runtime_cpu_pct`, `runtime_mb` | the Erlang runtime's part; on iOS both processor shares are the whole app's |
| `audio_in_kbps`, `audio_out_kbps` | BEAM Audio's media, without IP, ICE and TURN overhead |
| `gossip_in_kbps`, `gossip_out_kbps` | its gossip, counted the same way |

With each native report, about once a second, `sync` tells what places the sound in time.
Of several received streams it tells the one furthest off:

| Key | Meaning |
|---|---|
| `correction_ms` | calibration's correction in force: the Device plays that much earlier |
| `sync_error_ms` | how far playback is from its place on the shared timeline; positive is too early |
| `sender_clock_ms` | the sender's clock minus this Device's, as applied to the stream |
| `sender_rtt_ms` | the fastest round trip of that measurement, which can be wrong by half of it |

Empty levels mean no meter was available. A gap can
mean the engine stopped responding. These snapshots cannot prove continuous
or physically audible output. The speaker meter measures the combined mix.

## Session report for a time range

```sh
beamaudio report --last 15m --open
beamaudio report --from 22:50 --to 22:57 --devicename Kitchen
beamaudio report --ui          # sample recent playback and levels
beamaudio report --ui --history  # also catch up on older readings and joins
beamaudio report --summary --last 5m --deviceid ABCD
```

The Devices table separates playback, health and diagnostics. Playback uses
the last minute of native windows. Continuous requires packets in a continuous
window with no recorded interruption in that minute. It does not imply a
full minute of coverage or audible output. Health flags recent interruptions,
starvation and runtime stalls. OK means recent reads show no known trouble.
Diagnostics summarizes the latest join, stream and level history reads.
Missing levels leave meter values unknown without erasing playback evidence.

Collects joining, stream decisions and levels from every known Device in the
Session through one running local Device, then writes a self-contained HTML
page and its JSON data in temporary storage (use `--out DIR` to keep it). Without `--devicename` it uses
the first local Device in a Session. It only reads, under each Device's Inspect
policy. Inspect requests can cross multiple neighbours. Each relay forwards
a new request once and returns answer blocks along the first incoming path.
Older readers, relays or targets can limit coverage to two hops. Compare
`devices_answered` with `devices_known` before interpreting gaps.
Both counts concern discovered Devices. The expected Session total remains
unknown. The coverage table shows when each history was last read successfully
and warns when graph refresh fails. A received export does not establish that
the entire requested time range was measured. JSON retains graph coverage and
per-history `reads`, including receipt times, errors, requested cursors and page
metadata from the latest attempt and last successful read. Receipt times describe
the collector, not the age of the Device's underlying measurements.

With `--ui`, each visit samples the newest stream page and one page of
levels from the past minute. Devices not heard from go first. Diagnostics
can be Available even with older pages left unread. Sampling skips joins
and makes no claim to a complete history. Reload the page for new readings.

Use `--ui --history` for join history and bounded catch-up alongside recent
previews. Level catch-up requests cover up to three minutes at a time for
compatibility with older Devices. Updated Devices shorten rich pages to
fit the Swarm reply limit. Update the reading Device and CLI too, as older
readers require exactly 48 rows on intermediate pages. One-shot reports
still collect the requested history.

The coverage table and JSON `continuity` also retain history resets, stream
sequence gaps and retention boundaries across later successful reads. A reset
rewinds the next request to the report range. Replayed level samples are
deduplicated within each history generation. Each history retains up to 100
warnings and counts further omitted notices. JSON includes detection times and
available generation, sequence or time boundaries. These warnings describe
measurement continuity and do not establish audio loss. Sampling intervals
and join sequence gaps across Sessions are not treated as missing records.

HTML/JSON `playback_evidence` separates silent speaker signal, measured signal,
muted output, native playback faults and unknown evidence. Silence requires a
speaker peak at or below -96 dBFS and matching continuous native playback with
received packets. Quiet signals above that floor remain signals. Missing data
is never silence. The coverage table shows evidence at the report range's end,
which becomes unknown after 2500 ms without a level reading or after a failed
levels/streams refresh. JSON preserves historical sample counts separately.
Sample counts do not establish duration, complete coverage or audible output.

Reports use up to three concurrent history readers. Live collection starts at
most one Device per second, with no queued batches and one batch per Device.
`--every` is a minimum successful-read interval, with jitter and extra pacing
for slow reads. Join history is refreshed at most once per minute; failures
back off per history up to 120 seconds. Graph discovery runs separately at
least 30 seconds apart. Consequently a large Session takes longer to cover;
the coverage times show this delay. These client limits are supplemented by
shared runtime admission below.

Live exports have a 10-second deadline, and one-shot exports retain a 120-second
deadline. Stopping collection cancels active CLI processes. Already-sent remote
requests expire through the runtime's existing timeout handling. JSON
`reads.collection` records exported byte count, CLI duration and batch queue
delay, all measured locally. These byte counts do not include wire overhead.
Any BEAM Audio product can be measured. Needs Python 3.

`--summary` prints a few kB of JSON instead and saves nothing: for an AI or a script.
Each Device condenses its own histories, so little crosses the network, and
the `/ai` assistant and the MCP server read the same (Device API `session_report`). It
gives coverage, playback, levels, delays, joining, queues and load, and the worst faults
and latest stream changes with times, for up to 2 hours. At most 16 Devices are
described, the most troubled first; the rest are counted. `--deviceid ID` reads one
Device. `null` is unknown, and a Device with a build from before 2026-12-25 appears under
`not_answered`. Output names are left out, since they can hold a person's name. See
[how to investigate](../../../docs/INVESTIGATING.md).

`--ui` starts with the last 15 minutes (`--last` or `--from` for more), then asks
each Device as capacity allows (minimum interval ten seconds by default), keeping data in
memory, also what the Devices have since discarded and what a Device that left had
told. The page is at http://127.0.0.1:8700/, for this computer only. It can show
the last 15 minutes, the last hour or everything. Ctrl-C saves the whole
collection in temporary storage (use `--out DIR` to keep it). It first says it is
aborting, and after 30 s quits even if the save has not finished. The reads are Session traffic themselves, so
choose a longer `--every` in a large Session.

Live collection first requests one page each of recent levels (last eight
seconds) and stream decisions. When behind, it alternates recent pages with
up to four older pages per history per visit. “Partial · collecting” means
older data is still pending. Stopping early can leave gaps. One-shot reports
have no page limit. For manual inspection, `inspect levels` and `inspect streams`
accept `--max-pages N`. Resume streams with `--before-seq` and the lowest
sequence received in the same history.

The page starts with coverage: Devices that did not answer, failed or incomplete
reads, discarded history, and how much of the range playback was measured. Unknown is
drawn hatched and never counted as a success. Drag the timeline to zoom, and
every figure except the Device table follows. Curves show levels, the sender's
calibration's correction, sync error, the sender's clock,
and the Device's own volume, output after it, late packets, gain, limiter, each
Device's own delay, the Response time, network traffic, processors and memory on one
time axis. Tables show each Device's outputs and the longest queue on every gossip
lane. Device counters run
from each stream's start to collection time. A Device the Session has never seen cannot
be reported missing. The report contains Device names, so treat it as private.

## List Session Devices

```sh
beamaudio                         # starts the audio-disabled CLI Device
beamaudio list              # print the Monitor list once
beamaudio list --json
beamaudio list --die-off 5000 --t-max 120000  # milliseconds
beamaudio get devices ba-monitor-SESSION_ID
```

The first command starts the persistent CLI Device and returns to the shell.
It restores its saved Session on subsequent starts. On its first start, it uses
the monitor's last saved invitation if available; otherwise it starts idle.
Run `beamaudio` again to check that it is already running. Bare `list` selects
a reachable local Device: CLI first, then a Monitor, AVOIN, or another
managed Device. Stale records are skipped; with none running it prints an empty
list without starting anything. `--devicename NAME` selects a specific Device. Both
commands accept `--all` for compatibility with existing scripts.

The selected Device sends a signed Session-wide request and prints the same
Session and Device rows the Monitor refreshes. `--json` returns the established
array of responder names and IDs. The list has no Device-count cap. Collection
ends after five seconds without a new Device reply or after two minutes total.
The signed request and answers carry the deadline. Devices reject or stop
forwarding them after it. Both CLI timings accept 1 to 120000 milliseconds.
For a Session with older builds, use `--t-max 60000` or less.
The network expiry uses UTC, so badly skewed Device clocks can cause early or
late expiry. The table includes known Devices that timed out. Devices that
have never been seen and fail to reply may be absent.
The request and replies travel through the connected gossip graph, so all
intermediate Devices must also support this protocol. The Inspector itself is
included. Terminal output includes meters that Devices share under their
Inspect policy.

## Inspect consent and log downloads

The Device's **Inspect** choice gates private metrics, meters, playback analysis
and runtime-log downloads, independently of Calibration. It uses the ordinary
Always / Ask / No approval pipeline and never changes audio consent or scheduling.

- Always: inspection is approved.
- No: inspection requests are refused.
- Ask: an inspection request names the requester in the Device's **Requests**
  panel. Its user chooses Approve or Decline; until approval, the reply reports
  `waiting_for_approval`. Declined requesters are not asked again until the
  choice changes. The current implementation enables local Inspect consent on
  approval; persistent requester-held signed grants are not implemented.

```sh
beamaudio call device --devicename ba-monitor-SESSION_ID --request '{"method":"audio_diagnostics","device":"PUBLIC_DEVICE_ID","options":{"meters":true}}'
beamaudio call device --devicename AVOIN --request '{"method":"answer_consent","key":"inspect","allow":true}'
beamaudio inspect ba-monitor-SESSION_ID --deviceid PUBLIC_DEVICE_ID
beamaudio inspect ba-monitor-SESSION_ID --deviceid PUBLIC_DEVICE_ID --state
beamaudio inspect logs ba-monitor-SESSION_ID --deviceid PUBLIC_DEVICE_ID --output /private/path/phone-runtime.log
beamaudio inspect logs ba-monitor-SESSION_ID --deviceid PUBLIC_DEVICE_ID --tail 32000 --output /private/path/phone-recent.log
```

`--state` asks the target for its own current neighbours, discovery state, local
Device list, direct-path setup counters, exclusions, clock and receiver state.
It prints the target view alone, avoiding confusion with the Inspector's own
snapshot. The target and local Inspector must run updated code, and the target's
Inspect policy applies. The allowlisted reply is limited to 32 KiB and 128 Device
rows; an oversized view returns unavailable rather than a partial Device list.
Without `--deviceid`, `--state` inspects the selected local Device.

`session.neighbour_search` shows the target, accepted count, contacts tried,
pending requests and phase (`searching`, `backoff`, `waiting` or `idle`).
At the default target of seven, a new Device with three or more contacts
probes three together. The first second allows 3, 2 and 2 candidates from
those branches, including the contacts themselves. After that any branch
can fill vacancies. Four-neighbour load fixtures use sequential probes.

A Device can be connected while still searching. Below target, searches
back off from 5 to 60 seconds. An isolated Device that tried contacts
retries immediately.

Updated targets also include per-path `ice` summaries: STUN check/response
counts versus actual data packets, candidate types/families and working pairs.
These are on-demand reads of the current ICE agents, not cumulative Session
totals. Candidate addresses and credentials are omitted. An unavailable ICE
read is marked explicitly, rather than reported as zero traffic.

Monitor ID columns use stable public Device-ID prefixes, matching app cards;
the run ID remains in the full Device label. ANSI monitors draw red boxes around
running microphone or system-audio sources. Plain/JSON output stays uncoloured.

`--tail N` selects the last N bytes (1–1,048,576), rather than lines; the first
line may be partial. It works with existing runtimes that support Inspect logs.

`inspect logs` downloads as signed reads (`swarm_reads`); USB is unnecessary when
the Device is reachable. Each chunk is at most 8 KiB and checks current Inspect
approval. `--log` accepts only `runtime.log` (default), `runtime.log.0`,
`runtime.log.1`, `runtime.log.2` or `audio-engine-crash.txt`; arbitrary paths,
settings and identity files are unavailable. The output must not already exist;
it is created with mode 0600. A download is limited to the initial file size,
detects rotation/truncation and removes its partial output on failure. Treat
downloaded logs as private. No USB file-copy tool is involved.

`audio_diagnostics` without `options` reads the current state. Requests use the
signed capabilities path and require `capabilities_read` on the target. The same
Ask procedure applies to the Device's own microphone (Recording) and speaker
(Playback) buttons: pressing them under Ask raises a local request; under No they
do not turn on.

`monitor --metrics` now exposes `audio_meters.receive_max` and
`audio_meters.output_submitted` separately. The latter is the native engine's
mixed output as handed to the platform, before physical output. Missing/stale levels
are unavailable/waiting, not proof of silence. The channel's speaker meter prefers
submitted output; `audio_meters` retains both stages. Check ages and the Handler
cache age (`audio_diagnostics["diagnostics.age_ms"]`).

Media connection setup is reported per step. Each current transport counts
toward `transport.stage.STAGE`, one of `offer_pending`, `no_offer`, `no_answer`,
`no_local_candidates`, `no_remote_candidates`, `ice_new`, `ice_checking`,
`ice_failed`, `dtls`, `dtls_failed`, `channel` (connected, waiting for the
data channel/decoder) or `open`. Candidate *types* seen on each side appear as
`transport.local_candidates.TYPE` / `transport.remote_candidates.TYPE` (`host`,
`mdns`, `srflx`, `prflx`, `relay`); addresses are never reported.
`transport.ice.stun_urls` / `turn_urls` count the configured ICE server URLs,
never credentials. Every platform uses `ba_media_session:ice_servers/0`: the
`ba_transport` `native_ice_servers` override, else `ba_device` `direct_stun_urls`
(public STUN by default). No TURN relay is configured by default. A transport that stops before opening names its step in the
failure reason: `setup_timeout_ice_checking`, `setup_timeout_no_answer`,
`transport_failed_ice`, `transport_failed_dtls` and so on. The console prints
these as a `Transport setup:` line. Signalling that arrives for an attempt that
already ended counts as `stale_media_signal`, separate from
`invalid_control_or_attempt`. Typical reading: `ice_checking` with only `host`
candidates on both sides and `0 STUN / 0 TURN` means the peers cannot reach each
other directly and have no relay.

`audio_trace` holds up to 16 recent failures under keys `"1"` to `"16"`, each
with stage, coded reason and age. It contains no PCM, credentials or packet
payloads. Analysis OFF omits traces and optional summaries, stops native progress
collection and new trace recording; essential safety/failure counters remain.
Meters OFF bypasses Erlang sample metering and omits meter values immediately.
Counters may include earlier enabled periods; compare fresh deltas within one
binding/process lifetime. The headless test sink is tagged `output.backend:
test_sink` and measures accepted test output, not hardware playback.

## Lifetime and local state

Names contain 1–48 letters/digits, dashes or underscores. Each Device uses an
owner-only state directory beneath `filename:basedir(user_data,"beam-audio")/devices`;
`BA_CLI_HOME` overrides that devices directory for isolated runs. Its new CLI
identity is a 32-byte `identity.seed` file with mode 0600 in a 0700 directory;
this is OS file protection, **not Keychain encryption**. Native app identities
and their Keychain entries are untouched. Native children do not receive the
identity seed. The Unix socket is random per instance and mode 0600; commands
also verify the recorded instance. Do not copy an identity into simultaneous VMs.

`stop device --devicename test1,test2` leaves or ends Sessions and waits for local
teardown. `kill device ...` ends the runtime processes and their children at once
(SIGKILL; on Windows `taskkill /F /T`), found by the random instance on their
command line, so also one that is frozen or still starting, and removes their
process records. Bare `kill` and
`kill device` both select all local CLI Devices; `--devicename NAME` narrows the
selection, while `--all` explicitly selects all. The older `kill device --all --yes`
form still works. On Windows it asks the Device to end itself.
`--all` affects only this CLI's managed names. Stopping a Device preserves its Session return intent and privileges.
Names, identity and Device audio settings/history remain. Run `new device`
again under the same name to load those settings and return to saved Sessions,
as the desktop and phone apps do. A new name starts with an empty state.
Explicit creation, joining and audio flags apply after the Device starts.
`start device` and saved group-startup recipes are not implemented.

## Configuration history

```sh
beamaudio history test1
beamaudio undo test1
beamaudio redo test1
```

The same OTP owner records the three audio switches from CLI, app and supported
internal setters. History is bounded to 100 undo steps, with names such as
“Enable microphone”. The settings persist across restarts; the undo history
lives only while the Device runs. Undo may take a grant back, Redo may not
give one again.
A no-op or failed edit adds no step; editing after undo discards redo. Concurrent
stale undo/redo fails clearly and retries carry a command ID. Inspect returns a
small revision/consent/history summary; `history` includes entries.

## Settings file

The repository's master settings, `src/Swarm/base/configuration/system.device.config`,
are a plain-text file you edit. They are public, so keep Session links and other
personal defaults in `device.local.config` beside it: Git ignores that file, and
`scripts/device-settings.sh` adds it after the master, where a later entry wins.
Together they give every Device its defaults: the CLI build writes them to
`builds/Audio/` and the web app build to `builds/Apps/webapp/`,
those launchers pass it as `BA_DEFAULT_SETTINGS`, and `azure-lab.py` copies them
to each lab VM. A Device uses a master value for whatever it has not set itself
and never writes it into its own file below.

Every Device (CLI, web, Mac, iOS, Windows) keeps its settings in one plain-text
file, `user.device.config` in its state directory, owned by `swarm_settings`. It holds
Erlang terms (`file:consult/1`) and may be edited by hand while the Device is
stopped. Every change is written within 200 ms and atomically (temporary file,
then rename), so after a crash the Device starts from the last saved settings. An
unreadable file is kept as `user.device.config.broken` and the Device starts from
defaults. Until 2026-12-28 the file was named `device.config`: a Device moves it to the new
name when it starts. An older build does not read the new name. Every configuration read goes through `swarm_settings`: the file may
override environment variables (`{environment,#{"BA_..." => "..."}}`) and ba_device
application settings (`{runtime,#{key => value}}`). Secrets never go in it: the
identity seed stays in its own private file. `output_delays` holds what each output
corrects by, per Session, from calibration. Installing or rebuilding an app keeps this
file. Hardware failure is separate observed state. Shared Offset, Session memory, ephemeral
exclusions and Session membership are not in Device audio history. Saved intent
cannot revive a Session, bypass OS permissions or restore packet/clock state.

An externally killed VM may leave `running.json`/`launch.json` and its socket.
Duplicate/stale records are rejected rather than risking two VMs sharing an
identity. `kill device --devicename NAME` clears them (reporting `gone`) and keeps
`identity.seed`.

Expected native write/closure failures fence and flush affected playback, report
an error and retry through the receiver without restarting Sources or
transports. Unrelated publishing survives. Unexpected receiver crashes
can still cascade under the existing audio supervision tree; a general supervision
redesign is not claimed. Policy/route changes can still reset control sessions;
ordinary lease renewal is a separate path. Maximum-Offset continuity and measured
physical alignment remain open.

## Checked without hardware

```sh
python3 tests/Apps/control/cli-smoke.py
python3 tests/Apps/control/cli-session-integration.py
python3 tests/Apps/control/cli-config-integration.py
python3 tests/Apps/control/cli-session-memory-integration.py
python3 tests/Apps/control/cli-api-integration.py
```

The first checks two idle real VMs, identity isolation/reuse, protected endpoints,
wrong-instance rejection, duplicate names, timeouts and stop/kill. The second uses
a temporary loopback Reception, explicit system clock reference and shortened sample
window to check admission, invitations, shared readiness and scoped inspection.
Both keep all audio disabled and clean up runtimes; neither uses the shared Reception.
77 focused EUnit checks cover the shared API, freshness predicates, helper-secret
removal, output-failure process preservation and existing audio/clock protocols.
CLI/native helpers compile. Real mic/speaker/broadcast, OS permissions, sustained
media, interruptions and scheduling/listening remain user acceptance checks.

The configuration smoke starts only an idle Device: toggling saved mic intent in
that fixture never starts capture or creates a Session. It checks persistence and
undo/redo across real VM restarts. Seven configuration unit tests cover history
bounds, no-ops, branching, stale revision/retry, internal setter ownership and save
failure; no hardware use is implied.

The Session-memory smoke uses only the public CLI executable against two real
Devices and a temporary local Reception. It checks metric JSON with audio OFF,
identity and Session return across restart, Forget persistence, another Device
remaining joined, and explicit rejoining. It uses no internal probe commands.

The API smoke uses the public executable with one idle temporary Device and no
Reception. It checks method discovery without creating state, generic calls,
stdin/Unicode/type preservation, Session selection and Device API error
propagation. Audio stays OFF. Non-public operations and caller-supplied instance
credentials are rejected.

### Independent desktop instances

`beamaudio new AVOIN --next-instance --web-assets DIR --web-port 0`
atomically reserves the first unoccupied managed name: AVOIN, AVOIN-2,
and so on. Each name has its own identity/state and receives a separate web port.
Without --next-instance, exact-name behavior is unchanged. Occupied/stale records
are never overwritten; inspect/stop stale instances explicitly. This hardware CLI
remains macOS-only. The product Web shortcut instead reopens its exact named
Device (`AVOIN` by default), starting it with the same saved identity when
stopped. Set `AVOIN_DEVICE_NAME` to explicitly use another named Device.
An attached shortcut does not stop a Device it did not start. Stale records fail
instead of silently allocating a different identity.

## Web app: `beamaudio ui`

```sh
beamaudio ui --assets DIR      # or export BA_WEB_ASSETS=DIR
```

Starts the standard Device (`AVOIN`, the one used when `--devicename` is omitted) with
its web service on port 8766 if it is not running, prints the URL and opens it in the
browser (`--no-open` skips that; `--web-port N` picks another port). By default it serves the core Main and Share pages from
`builds/Apps/webapp/assets`. Use `--assets` or `BA_WEB_ASSETS` for another frontend. On a running
Device, `beamaudio ui` starts the web application in place or reopens its existing
URL. When the requested asset directory or port differs, the CLI restarts only
the web service to apply it; the Device itself keeps running. Each invocation selects its own UI. An omitted port
keeps its current value. Run
`beamaudio monitor` to see what it is doing.

## Session diagnostics

The full name is `beamaudio-cli`. Use **CLI** in conversation and UI. The
`beamaudio` command can join an existing Session from its invitation and inspect its
Devices from a terminal; no product UI is required. Read
[CLI usage](README.md) before writing a custom probe or driving an
app to investigate runtime/audio behavior. Use the public CLI for high-level
regression tests where it exposes the required operation.

From this repository:

```sh
scripts/cli/beamaudio monitor --metrics --invitation-file /private/path/session-link.txt --once --json
scripts/cli/beamaudio inspect DEVICE_NAME
scripts/cli/beamaudio monitor DEVICE_NAME --metrics
scripts/cli/beamaudio get methods
scripts/cli/beamaudio call snapshot DEVICE_NAME
```

The invitation-file form joins an independent audio-disabled observer; omit
`--once --json` for a live terminal display. It works with a valid invitation
for the target Session, including across machines; a Session ID alone grants
no access. `--devicename` instead attaches to an existing local Device. Build
the core if needed; native audio helpers are unnecessary for observation.

`call device` forwards any declared public Device command as JSON through the
same Session router and API as the apps. Omit `--request` to read one object
from stdin (including redirected files). Pass `session` to target a scope and
preserve API fields/types; the Device validates arguments and privileges. New
public API commands need no individual CLI wrapper. Use this path for control
and regression tests before adding bespoke switches or internal probes. It does
not expose arbitrary Erlang module/function calls.

For asynchronous audio controls, send `audio_control` with `control`
(`broadcast`, `microphone` or `speaker`), a boolean `enabled` and a
unique `request_id`. The acknowledgement returns a pending request.
Read `handler.audio_controls.current` for the latest outcome per control
or `handler.audio_controls.history` for recent superseded or replaced
requests. Confirmed audio state is under `handler.audio`.

For an agent-created observer, use a private invitation file and a separate
temporary `BA_CLI_HOME`, keep audio OFF, and retain the visible **CLI Mac**
(or CLI + platform) label. A CLI observer is an ordinary Device with the
Session privileges it holds. At completion,
stop only the observer you created (`stop device --devicename ba-monitor-SESSION_ID`)
unless the user requests continued monitoring. Do not stop the user's Devices.
Compare fresh counter samples and meter age/stage; moving meters or counters
alone do not prove audible playback or physical speaker timing. Keep invitations
and identity seeds out of logs, reports and commits. Visual/listening acceptance
remains user-led.

## Command grammar

`beamaudio VERB [WHAT] [DEVICE..] [--OPTIONS]` (`ba_cli_grammar`).

What to do, and to what, are plain words. Dashes are only for optional extras.

- No verb is `status`. A word that is not one of the verb's own is a Device
  name: `stop Kitchen`, `monitor AVOIN`, `stop a b --yes`. No name means
  the default Device (`AVOIN`), except that `kill` takes every local Device.
  A Device named like a verb's own word (`all`, `once`) needs `--device NAME`
  (short for `--devicename`).
- `all`: `list`, `monitor`, `calibrate`, `measure`, `stop`, `kill`.
- `ui` starts the Device with its web UI and opens it; `url` prints its address;
  `graph` prints the Session's graph as JSON.
- `new Kitchen` makes a Device, optionally with `join LINK` and `enable speaker,mic`.
  `new monitor` makes one that plays no audio (the reusable "CLI" Device),
  `new session NAME` a Session on the selected Device (prints its link; a Device
  already in a Session refuses).
- `join LINK` joins a Session. `leave LINK` or `leave ID` leaves one, `leave all`
  every Session this Device has open. `leave` alone leaves its first open one.
- `set WHAT VALUE` changes a Device or its Session: `set responsetime 90ms`,
  `set mic enable` (also `speaker`, `broadcast`; or `disable`), `set config debug true`,
  `set on-air` and `set on-air off`.
- `call METHOD` sends a Device API method without arguments; with arguments,
  `call '{"method":...}'`.
- `measure counters [all]` reads the packet counters; `measure start`, `stop`,
  `read` and `record` are the opt-in sampling.
- Older spellings (`--stop`, `--ui`, `stop device --devicename X --all`, `air on`, `responsetime 200`,
  `set enable mic`, `config set debug true`) still work.

`stop` and `kill` that reach more than one Device (`--all`, a name list, or
`kill` with several local Devices running) refuse with `confirmation_required`
and list the Devices; add `--yes` to apply them.

`--select /REGEX/` selects Devices by a regular expression on their names, in
place of `--devicename`. For local verbs it matches the local Devices; for
`list` it filters the Session's own answers (every Device reports its name to
the `devices` request), so a remote Device is found by name without a new
protocol. `--select` with `--devicename` is refused; no match is `no_matching_device`.

Not built yet: `start`, `sleep`, `new invitation`.
`beamaudio help` prints the grammar and examples.


### Shared collection admission

Reports, monitors and assistant diagnostics through the same local Session
origin share three remote diagnostic-read slots and two Session-collection
slots. The runtime queues at most 12 callers, for at most five seconds. Excess
work returns `busy`; report readers use their existing retry backoff. Monitor
output shows collection errors, and monitor JSON exposes `collection_limits`
with active, waiting and rejected counts. Controls and ordinary capability
lookup do not consume diagnostic-read slots. Independent Device origins have
separate limits. Incoming provider work and already-sent remote requests are
outside these admission limits.


Read-only CLI collection commands follow their connection lifetime. Stopping a
report process or interrupting its CLI request stops the local waiter and Session
collection workers, including graph and summary workers. Pending local read
state and retry/deadline timers are discarded. Submitted controls keep running.
This does not recall replies already sent or introduce a remote cancellation
message. Native app/HTTP disconnect handling is outside this CLI change. Closing only
the browser page leaves `report --ui` running until the terminal command stops.


### Gossip background work

Report traffic and repair exchanges share two alternating background queues in
the gossip owner. Each holds up to 128 items; up to four items run per 5 ms
turn. Items older than two seconds or belonging to a replaced Session context
are discarded. Session settings, controls, ICE setup and timing folds retain
immediate handling. This does not impose a hard bound on the Erlang mailbox.
Optional per-Device `gossip_scheduling` in graphs and report JSON gives pending,
processed, dropped and expired work counts. Missing counters mean unavailable.
Processed counts are attempts, not proof of accepted or delivered records.
Queue measurements include deferred items. Compare collection-origin and
provider queue histories before attributing a backlog to VM capacity.


### Slow-operation observations

`inspect streams`, HTML/JSON reports and compact summaries include
`runtime_stall` events for selected calls taking at least 250 ms, plus existing
long-scheduling, garbage-collection and late-timer notices. These graph-backed
runtime notices no longer generate debug chat messages; ordinary runtime logs
remain available. Engine diagnostics without a complete graph equivalent still
use their existing chat notice. Report logs show
these events without enabling routine setup rows. Operation details give the
module/function/arity, caller process, start, elapsed time and queue sizes.
Elapsed time includes legitimate waiting and GC. Arguments and results are
never recorded. Calls emit their event on completion or failure.

Notification-derived starts are estimates. `session_specific=false` means the
runtime could not attribute a notice to one Session. `queue_includes_deferred`
distinguishes measured-call queues from the mailbox-only queue read on a runtime
notice. Four slow-trace rows per second per Session are retained, within the
existing rolling history. Inspect page metadata `runtime_stalls_omitted` counts
suppressed rows; a later emitted event also carries the intervening `omitted`
count. Correlate these observations with queue and load histories before
attributing a backlog to a particular cause.


### Retained-state repair progress

Graphs and report JSON optionally include each Device's `gossip_synchronization`.
It lists up to 32 peers and counts omitted entries. `comparing` means a comparison
is outstanding, `repairing` means an inventory mismatch or missing offered
records was observed, and `matching` means the last compared inventories matched.
The latter does not prove complete Session membership or state.

Rows include available `last_compared_ms`, `last_attempt_ms`, `next_retry_ms`,
`last_inventory_change_ms`, `last_match_ms`, `local_records`, `rounds` and
`last_missing_count`. The missing count concerns the latest offered page, not
an exact Session-wide backlog. New comparisons retry at roughly 1–10 second
intervals with jitter until inventories match or the connection closes.
Session settings lead bounded repair offers; other current durable state and
history rotate through the remaining budget. The wire protocol is unchanged.
