# Current plan

## Neighbourhood and gossip experiments — 2026-12-13

Measured quiet reports on 50 headless CLI Devices at neighbour target four.
Outgoing gossip bytes fell 98.06% with debug enabled. A single-VM forwarding
test also passed at 10,000 simulated nodes with four links each. Debug-off
idle traffic, abrupt loss of a 12-link peer, a replacement join and revision
replay on reconnect are now covered. Open links now check retained river state every
ten seconds with one rotating neighbour. Two priorities control relay forwarding.
Normal chat and trace traffic defer some copies and suppress confirmed
duplicates. Control remains immediate. All 300 probes reached all 49
receivers on loopback. Priority 3 saved only 3.32% more copies than 2
and added 139 ms on average to full delivery, so it was removed (owner
decision, 2026-12-13): control is priority 1, all chat including traces is 2.
Next compare latency and copies with realistic link
delay and loss before widening selective forwarding.

The 10,000-Device simulations favour testing target eight against four.
Nine gave only a small additional reduction in mean hops. The default is
seven (owner decision, 2026-12-13): 3.24 mean relays against 5.57 at four,
with about a quarter fewer connections than eight. Regression fixtures
that need sparse relay paths pin `neighbour_target => 4`.

Direct links are individual hops. Relays distribute each publication separately.
Keep the iPhone's upload bounded as listeners join. Measure source upload,
relay load, arrival delay and playback loss with multiple independent sources
before experimenting with route selection, upstream summaries or changing
neighbour targets. Compare actual degree as well as configured targets.

## Automatic Response-time recalibration — 2026-12-12

Live diagnosis: Automatic is on, both Macs are playing with local measured
means around 70–80 ms, and the iPhone is the only grant holder/writer. The
iPhone is broadcasting but not playing. Healthy listeners only gossip a delay
when they need an increase; lowering relies on the writer's own fresh samples.
Consequently a non-listening writer cannot collect the fresh low-delay evidence
needed to lower the current value. The iPhone's nonzero displayed average can
still represent older, decaying observations rather than a fresh control input.

Implemented: every Automatic selection resets to 1500 ms and publishes a fresh
setting revision, even if it is already selected. The initial calibration is
restarted with old observations cleared. Listeners share healthy measurements
in a bounded 16-second window, rate-limited through the existing Trickle timer,
so the writer does not need its own playback samples. Normal increases and the
400 ms Automatic floor are retained. The UI also accepts tapping the already
selected Automatic radio and waits for a new revision to confirm the request.

Follow-up: the shared UI view stream now includes that setting revision.
Previously it was stripped from updates, so successful calibration could still
show an unconfirmed-request error after 22 seconds. The focused regression
reproduced the omission and passes with the fix; all three view-stream tests
pass. Rebuild/restart the app hosting the UI's Device runtime to apply it.

All 19 policy tests pass. A four-Device CLI test passed the exact 350 ms / two
seconds / Automatic sequence, repeated selections at 1500 and 400 ms, and a
request from a non-grant on-air listener to the capture-only grant holder.
All listeners followed the recalibrated 400 ms setting. Participating runtimes
and the shared UI need rebuilding; no live settings or app deployment changed.
Continuous recalibration during quiet periods is not added by this change.

## 20 ms receive batching — 2026-12-12

Implemented `audio_packet_batch_ms => 20` in the shared runtime config, under
the existing wait experiment. Ordinary RTP can queue without waking the packet
worker for each arrival. Recovery/playback/probe budgets shorten the window;
pending repair, timing/recovery requests, capture and control remain responsive.
It adds up to the configured window per receiving/forwarding hop, not a fixed
minimum Response time. Native counters expose actual batch sizes, queue time,
deferred notifications, pressure wakes and queue drops. Zero disables batching.

An isolated native build and component checks passed. The four-Device 200 ms
CLI recovery test passed with 20 ms batching and no additional playback errors,
including 50/500/5000 ms faults and primary promotion/retention. A separate
zero-batching baseline passed: receiver turns fell from 236–258/s to 54–56/s,
with about five media packets/batch and 10.5–10.8 ms mean queue time. No running
app/Device was restarted or updated; iPhone/Linux/Windows and battery validation
remain open. The next product/native-engine build is needed to use batching.

## Reception discovery after shutdowns — 2026-12-12

Fixed the service lookup to exclude disconnected/dead socket owners before
randomly choosing its eight contacts. Previously retained advertisements could
fill the sample for five minutes and delay discovery of the remaining live
Devices. Presence uses the same process-liveness check. No wire/client change.
The focused regression reproduced the failure with 30 disconnected/two live
owners; all six Reception tests now pass. Live CLI reads confirmed Mac and Mac
Web eventually became mutual working neighbours while still probing old IDs.
The owner pushed the fix, and commit `639abc4` is now live on Reception (deploy
`dep-dceqt7a9lscs73ensad0`). Health returned HTTP 200/protocol 1, and Mac Web
reconnected to Reception and the iPhone. The native Mac app was not running at
the post-deployment check, so its reconnection is not yet validated. No further
mass-shutdown join test has been run against the deployed service.

## Full-screen connection graph — 2026-12-12

Source identification follow-up: each stream label includes its source
(On air, Microphone, DSP or a custom source key), including parallel/backup
routes. Source colours are red, yellow and blue respectively; unknown/older
reports stay neutral. Graph reports now include the existing bounded source
key. Air/Mic/Out levels stack vertically in cards. Focused UI/core unit checks
pass; rebuild participating runtimes/shared UI and validate appearance manually.

Compact toolbar follow-up: smaller controls everywhere, still smaller and
collapsed behind a hamburger button at widths up to 600 px. Legend is hidden
on opening and has a Show/Hide toggle. Close is independent in the upper-right
safe area with a 44 px touch target. Existing toolbar ResizeObserver keeps Fit
aware of menu/legend expansion. Syntax/diff checks passed; manual iPhone and
desktop validation and the product rebuild remain with the owner.

Follow-up: stream labels now match the Device name font size and scale with
the cards. Parallel routes leave room for their labels. Cards have a subtle
glow matching the outline colour, red for active sources. JavaScript syntax
and diff checks passed; appearance remains for the owner's manual validation.

OpenSound's shared UI now fills the viewport with the graph and overlays a
wrapping legend/control bar at the upper left. Lines are 65% of their previous
width. Audio labels name the actual sender and receiver once per direction,
follow the line and remain upright. Fit keeps Devices below the toolbar; the
Connections dropdown retains full endpoint/source details. Focused graph tests
and JavaScript syntax checks passed. Visual/device validation remains manual;
no app build, deployment or push in this change.

Follow-up: the graph toolbar now has a labelled Close button with a minimum
44-pixel touch target, using the existing dialog close/cleanup behaviour.
Source/diff checks passed; this UI follow-up still needs an app rebuild and
manual touch validation.

## Packet-thread wait experiment — 2026-12-12

Implemented the `audio_packet_wait_experiment` runtime setting, now enabled
in the shared master config. Received streams cap the interruptible packet-thread wait at half
`Response time * secondary-switch-fraction`; recovery/probe deadlines and pending
repairs shorten it. Incoming packets, captured audio and control commands wake
it immediately. Native `packet_worker` summaries are available through
`audio_streams` and requested Device audio measurements. Hardware render
callbacks and packet sizes are unchanged.

iOS Xcode builds now copy the current master config into the app's runtime
bundle on every build, including when prepared OTP resources are reused. The
app sets `BA_DEFAULT_SETTINGS` before starting BEAM. Saved Device settings still
take precedence. Config syntax, Swift syntax, Xcode project syntax and the
actual configuration-copy step passed focused checks; app build/deployment is
left to the owner. Linux already receives the master through lab deployment.

The focused four-Device recovery test passed at 200 ms with the experiment on,
including 50/500/5000 ms outages and sustained primary promotion. Local polling
timeouts fell substantially; physical-device battery savings and iOS, Linux and
Windows validation remain open. Packet batching/battery optimisation remains
to be considered separately; do not infer radio sleep from packet-thread waits.

Before receive batching, a read-only 20.2-second live Mac Web sample during iPhone audio playback
confirmed the experiment enabled at 1500 ms Response time: the packet worker
spent 99.0% of the interval in its event wait, averaging 3.70 ms per wait, with
about three timer expirations per second and no playback-error counter increases.
See PROGRESS and the retained native counter samples. This does not measure
battery use or the iPhone's own thread waiting.

## Opt-in Device runtime measurements — 2026-12-12

Implemented a Device-owned volatile recorder with an approved, separate sampler.
It starts only on request, samples selected audio/clock/network/runtime state at
a configurable cadence and accepts arbitrary named metadata/results. It records
send/receive envelope metadata and existing audio incidents while active. Stop
joins the sampler and keeps the results available in memory; killing the Device
removes the data. Inspect approval/revocation uses the existing Device flow.
CLI: `beamaudio measure --start`, `--stop`, `--record`, `--read`; no switch reads
status. There is no persistent history, new audio path or automatic activation.

The focused two-Device CLI check passed, including approval, real send/receive
metadata, periodic/custom records, pagination, stop retention and kill/restart
cleanup. The sampler reads existing native summaries; it does not record audio
waveforms or execute calibration. Future calibration code can publish measured
results/native recording references through the same generic record API.
See PROGRESS and the CLI README for details and validation limits.

## Ten-Device stream sweep — 2026-12-12

Implemented `beamaudio monitor --streams`: a flat JSON list of open audio
links (`provider`, `receiver`, `ssrc`). The existing CLI recovery test now has
`--stream-sweep`: one on-air Device, nine listeners, fixed 200 ms Response time,
60 ms interruption per still-connected listed link, one at a time without a cooldown, then
continuity assertions at every listener. The runner includes this variant.
The owner-local interruption API can select a provider and wait for the fault
to finish, returning actual drop counters. No audio or routing logic moves into
Erlang. The requested run passed: 18 listed links, 17 interrupted, one already
closed/skipped, 195 actual packet drops and zero playback-error deltas at all
nine listeners. CLI overhead remains between native drop windows. The run also
found/fixed graph reports being rejected after native diagnostic fields were
added. See the evidence and limits in PROGRESS; no phone deployment in this work.

## iOS extension engine host prototype — 2026-12-12

The owner approved testing a complete native engine in the broadcast extension,
controlled through a transport adapter with the existing engine commands.
Implemented behind `BA_BROADCAST_ENGINE = 1` in the shared iOS Xcode config;
default remains 0. No engine media logic is split between processes. Ordinary
playback uses the app host without starting a broadcast. Starting/stopping a
broadcast selects the extension/app host and restarts active streams. Seamless
media migration and detached-controller recovery are not implemented.

Next: owner rebuilds/prepares the runtime and deploys the app (including its
extension), then checks app-only playback, Photos capture, native host/counters
through `beamaudio`, foreground/background transitions, off-air and return to
app playback. Compilation is not proof of on-phone capture, extension hardware
output, memory headroom or continuous background media/control.

The recovery setting is now named `secondary-switch-fraction`, with inclusive
range 0–1 and default 0.2. It multiplies Response time; existing cadence, jitter,
deadline and history guards still apply. No UI setting was added.

## Live iPhone capture diagnosis and proposed follow-ups — 2026-12-12

Confirmed capture blocker: the iPhone ReplayKit extension copied PCM into an
AVAudioPCMBuffer before setting frameLength, leaving zero destination bytes.
Reproduced locally: -12731 before, noErr with preserved samples after correcting
the order. Source fix and one-time native copy-error logging are implemented;
iOS arm64 syntax check passed. The source fix compiled with the extension-host prototype; it has not been deployed.
Next: owner rebuilds/deploys iPhone app plus broadcast extension and restarts
broadcast; verify with audible Photos source and real Inspector/Mac counters.
Local Music silence under active capture is a separate unresolved observation.
See [evidence and limits](PROGRESS.md#confirmed-iphone-pcm-copy-failure-and-local-fix--2026-12-12).

Timing discussion (proposal, not implemented): capture currently publishes
sample position mapped to capture time, while each receiver applies the shared
signed Session Response time. Consider an authoritative presentation mapping
published at capture/stream-policy boundaries, with a policy revision and
explicit effective sample position for changes. Preserve RTP sample timestamps
and capture provenance; receivers still map the presentation schedule onto their
hardware clocks, account for output latency and report late/missing samples.
Do not treat writing timestamps once as proof of clock/speaker synchronization.

CLI direction proposed by the user, implementation deferred while diagnosing
live audio: noun/subcommand first, options afterwards. Prioritise `beamaudio`:
`beamaudio monitor`; `beamaudio device` defaults to info/graph;
`beamaudio device --create --join <url>`;
`beamaudio device --devices 50 --output json`.
Other examples: `bazure status --region ...`, `bazure device --devices 50
--max-per-vm N`, `bazure device --update`, `bazure list --on-air ...`;
`testall FILTER` selects names containing FILTER;
`testall regress --devices 50 --timeout 6`;
`build core`, `build mac`, `build web`. Define output format versus output-file
arguments and timeout units explicitly when implementing. Preserve a clear
public Device API and existing scripts while introducing the new entry points.
No CLI grammar changes have been made for this proposal.

## Configured recovery trigger and trace diagnostics — 2026-12-12

Implemented the system-level `secondary-switch-fraction` runtime setting,
default 0.2, with no UI config control. The preferred trigger scales with
Response time (40 ms at 200 ms, 1 s at 5 s), subject to jitter, actual deadline
and history limits. Faster recovery/parallel requests and packet-size changes
remain deferred. Battery optimisation: to be considered (see Deferred).

Native incident summaries and runtime/control/clock observations are now
shared through signed Session trace records and shown with existing chat
debug messages. Trace distinguishes observed outcomes from suspected stalls;
it does not claim to identify every physical-speaker or upstream-source defect.
See [implementation and validation](PROGRESS.md#configured-one-fifth-trigger-and-shared-trace-diagnostics--2026-12-12).

Next: owner listening/manual correlation of trace times with audible glitches;
qualify phone/Windows/Linux hardware, backgrounding and interruptions when those
platforms are tested. iOS notification hooks are implemented but unbuilt here.
No product app rebuild/deployment or broad regression in this change.

## Current audio recovery work — 2026-12-12

Implemented native arrival measurement, deadline-bounded RTT-timed packet
retries, native primary-stall/source notifications and Erlang provider-path
selection. Recovery no longer gives up after one request per input; recovered
packets no longer hide a silent primary. Discovery carries bounded upstream
paths, rejects dependent providers and withdraws held paths when dependencies
change. Direct origins are preferred when confirmed; independent relays do
not wait for an origin's reply.

The full four-Device `beamaudio` scenario passed locally at fixed 200 ms:
50/500/5000 ms primary-RTP drops, actual backup delivery, different-Device
primary promotion while blocked, retention on return, independent registered
provider paths and zero additional missing frames/late packets/playback jumps
at all listeners. First backup recovery was 22.9/22.9/24.7 ms. The previous
failed promotion/missing-audio run is retained as historical evidence, now
resolved by the focused local checks. See [current validation](PROGRESS.md#backup-retries-primary-health-and-independent-paths--2026-12-12).

Run `python3 tests/control/audio-backup-integration.py`; use
`--primary-switch-only` for baseline plus sustained promotion, or
`--baseline-only` for steady measurements. The existing `--forwarding` entry
point delegates to this CLI scenario.

Next: qualify remote networks and other target platforms when requested;
local null-output playback does not prove physical speaker continuity.
Relay path metadata requires updated runtimes; mixed-version relay behaviour
remains unqualified. Keep the existing sender `audio-flowing` counter issue
visible for a focused CLI-readiness fix. Migrate remaining legacy probe-driven
system scenarios when working on them, using the public CLI.

Current design: [design](DESIGN.md). Implemented work and validation
limits: [PROGRESS](PROGRESS.md). Historical plans and unselected ideas are in
[old stuff](old-stuff/2026-12-07/README.md); they are not current requirements.

## Deferred

- Battery optimisation: to be considered. Larger packets and fewer wake-ups
  remain deferred; no packet-size or faster-recovery changes in this work.

## Now

PCS iPhone network-change fix is now observed live: metadata-only notifications
log reconnect=false and preserve paths. ThinkPad links still fail on both phones
with spare neighbour capacity, while the Mac eventually connects. Compare the
successful Mac ICE route with failed phone checks through updated CLI state
inspection; do not assume school filtering or change the search policy.
The UI still lists accepted local neighbours, not everyone the graph collector
can reach. New graph cards/Live pause, source outlines and consistent Device IDs
are implemented; rebuild apps and manually check interactions on phone/desktop.

ThinkPad follow-up: fresh Inspector setup can succeed through its public IPv4
NAT candidate, while previous Mac attempts repeatedly expired. On-demand ICE
check/data counters now narrow future failures. ThinkPad answers existing
capabilities but not the new state read; its runtime.log is unavailable. The
standalone Windows/Web launcher now enables retained logging. Rebuild Windows
to obtain its side through CLI before attributing the delay to school Wi-Fi or
changing discovery/ICE timeouts. School-network comparison with a hotspot is a
useful subsequent check when physically available.

The retained 16-Device failure is traced to stale capture monitors during
off-air; monitor cleanup and pending-stop reconciliation are fixed locally.
The cleanup step also accepts the CLI kill command's list reply. Confirm with
the next owner-run regression; preserve retained logs as before.

Audio command, mute-confirmation and observer diagnostic jobs now have local
owner links/monitors and joined cancellation on normal shutdown.

The local graph now patches changed fields directly, with no rebuild or graph
sampler. Copies are returned on request; Devices publish their own clock and
bounded counter updates. Keep module boundaries unchanged until responsibilities
are reviewed against this data ownership. Reception should do only the minimum
setup needed to get Devices talking; audit remaining ordinary-control fallback
callers separately. Bans remain deferred.

Regression playback selects the shared native null-output adapter, retaining
full decode/render/meter checks without opening OS speakers. Qualify Windows
and Linux builds when those targets are next built.

The 16-Device publication/notification race is fixed locally. Preserve runtime
logs for any subsequent failure. The later off-air failure is now traced to
stale capture monitors, as recorded above. Test cleanup now runs before the next test;
audio phases always attempt off-air, falling back to publisher teardown.
The 64-Device test exposed a fixture clock misconfiguration; generated settings
now select local SNTP. Qualify this on the next owner-run regression.

Monitor collection replies now return only to the requesting Device, with
transport counts and optional regression caps. One Device-local graph now owns
published sections and ready snapshots; remote collections remain fresh.
Rerun the 128-Device test to
compare measured traffic and CPU; profile remaining bursts before changing
crypto. Bans remain deferred by the owner.

1. The four reviewed ownership issues now have local fixes: standalone engine
   statistics, Registry/pg recovery and temporary Device-owned work. See the
   [ownership review](OTP_OWNERSHIP.md) and [validation](PROGRESS.md).
2. Keep Session as an invitation/gossip namespace, not an independent actor;
   qualify failure recovery on target platforms when those builds are tested.
3. Reuse, module boundaries and dependency restructuring remain deferred.

## Large Session problems

- **Mass leave (open, not critical).** When most of a large Session leaves at once, the Devices
  that stay can lose every provider and every neighbour together. 2026-12-13: about 95 of 100
  Devices (the Azure lab) were shut down and the iPhone XR was without a source for 20–40 s.
  Its log showed six bursts of 8 neighbour attempts, one a second, every one to a dead Device,
  growing apart from about 24 s to 60 s, and the same dead Devices tried again. Failures arrived
  one at a time over two minutes (ICE consent, 4–6 s each). Reception already skips disconnected
  owners (see 2026-12-12 above), yet dead Devices were still being introduced for over four
  minutes; whether abrupt power-off is not covered is not checked.
  Ideas, cheapest first: remember failed contacts for a few minutes so a search tries fresh ones;
  a Session-wide `leaving` farewell (the Device's ID only) so survivors know the dead set by
  elimination from the roster; leave only after the downstream listeners have reattached
  (make before break, also on SIGTERM); neighbours spread over join batches and networks;
  a last-resort direct attempt to the publisher, jittered and bounded by `capacity`, only when
  every provider and neighbour is gone. Non-interference principle: a Device leaving must never
  force the ones who stay to find something new at that moment.
- **Two broadcasters with the same source key through one relay** was fixed by naming streams
  `<source>@<incarnation>`; `audio-backup-integration [default]` still has a rare race where listeners 2 and 3 both relay
  through listener 1 and listener 1 gets no backup.

## Current gaps

- **Ban retention:** Ban in live gossip is valid design; Kick is requested Leave,
  allowing rejoin unless banned. The current author persists ban records via
  `remember => true`; live-only retention and the saved privilege conversion
  need a separate focused change.
- **Recovery qualification:** local checks cover Registry/pg replacement, old
  resource/job teardown, fresh grants and pushed views. Active playback on
  iOS/Windows still needs platform validation.
- **iPhone network changes:** logs show reconnects with identical recorded
  Wi-Fi path properties. Check gateway/address/route changes before narrowing
  reset policy. The diagnostic fields alone do not prove a cellular switch.
- **Playback validation:** existing graph counters can prove one successful
  playback run but do not by themselves prove an interruption-free test phase.
  Improve assertions using interval snapshots before adding new telemetry.
- **Physical/platform checks:** software timing is not speaker synchronization.
  Locked-iPhone broadcast recovery, network handover, Windows behaviour and
  package minimum-OS compatibility remain validation questions, not successes.

## Next

After the design gaps are settled, choose one small implementation batch with
its focused checks. No broad rearrangement, new monitoring subsystem, backend
replacement or compatibility migration is included in this cleanup.

## Direct transport

Ordinary Session data and media belong on Device-to-Device paths. Reception
provides introduction/setup, not an application relay. Review actual fallback
sends before claiming that every current path follows that boundary. A TURN
relay is deployed on its own VM (see [Reception](PROTOCOLS.md#4-reception-boundary)); it
replaces gossip relayed via Reception for paths that cannot connect directly.
The [join-only proposal](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented)
would end live Reception connections for settled Devices; it awaits review.
