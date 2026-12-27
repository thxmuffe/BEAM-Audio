# Current plan

Next architecture review — [Swarm interface and examples](SWARM.md). Agree on the first request and reply contract in the [extraction plan](#extracting-swarm) before moving code.

Rebuild the Mac and iOS core before AVOIN packaging. Verify Mac sandbox startup, audio helpers and the Apple upload checks.

Install the Android tester APK on a phone and verify joining, speaker output and microphone.

Measure time to first recent levels per Device and older stream coverage in a large Session after rebuilding the CLI. Compare freshness and timeouts with the same three-worker limit before increasing concurrency. Coordinate the proposed native directory move with the Windows driver integration.

Verify playback, microphone and system capture on hardware after the native engine split. Check volume keys and output route changes on each hardware adapter.

Check the manual, documentation and preview notices after the next website deployment. Verify the privacy URL before changing App Store Connect.

Verify native packaging and open Speaker layout after the AVOIN source moves.

Local CLI late join passed. Check Mac ON AIR before playback starts, then verify the local speaker, mic and capture fills on Mac and iPhone.

Focus cleanup on Erlang and C++. Check finite choices for internal atoms or enums and keep wire conversions at the boundary.

Local healthy and late-join tests showed no consistent savings. Before considering
buckets, measure sparse differences in large inventories under controlled loss,
including repair bytes per Device-minute and time to recover missed settings.

## Immediate priorities before more development

1. **Validate the current changes in a small real Session.** Use freshly built
   core/product apps. Check Session name, response setting and active broadcasts
   arriving on new Devices without rejoining. Repeat an iPhone Wi-Fi/mobile
   transition with speaker toggles. These are the first live checks, not proven
   outcomes of the unit tests.
2. **Compare the same Session with reporting stopped and running.** Check
   control responsiveness, cancellation, origin/provider queues and the new
   repair/stall evidence. Fix observed failures before adding more mechanisms.
3. **Scale gradually after the small run.** Validate CPU and memory headroom
   with a small Azure deployment before returning to the large stress test.

The pre-test smoke check passed through the real gossip GenServer and timers
with mock transport. A lost comparison retried automatically, and a matching
sealed reply passed the deferred queue and cancelled the retry. No additional
runtime change was needed for this check. Full platform builds and live tests
remain to be done.

Further recovery changes, distributed surrogate requests, measurement reduction
and UI improvements remain queued pending these observations. Keep the Mac ON
AIR delay on the live checklist. If it persists, measure click, bridge
acknowledgement and capture confirmation separately.

## Recovery and reporting after the 25 December scale test

This is a proposed implementation sequence. It does not claim the crash cause,
the Session size limit, or a tenfold reduction has been established.
Numeric evidence comes from overlapping, incomplete captures, not a census.

1. **Repair network recovery first.** Trace ExICE UDP enotconn handling across
   Wi-Fi/mobile transitions. Close and replace failed transport ownership using
   existing OTP lifecycle handling. Prevent repeat error processing and bound
   repeated logging at its source. Preserve counts and first/last occurrence.
   Fix project adapters first; propose an upstream dependency change when needed.
   Verify repeated transitions and speaker toggles, including partial recovery.
   Check iOS memory and Jetsam headroom alongside the UDP `enotconn` error flood.
   Do not suppress errors as a substitute for repairing the connection.
   The project ICE adapter now retires a disconnected agent and uses existing
   path failure handling. All 18 direct-path unit tests pass. Next validate
   Wi-Fi/mobile/Wi-Fi and speaker toggles on the iPhone before continuing to
   evidence coverage. Repeated-error counters remain unimplemented because the
   agent terminates at the first owned-socket `enotconn` notification.

2. **Make evidence coverage honest.** Separate membership discovered, reachable,
   answered, history range received and freshness. A 1/1 discovery result must
   not imply full Session coverage. Show an unknown total without an independent
   expected count. Preserve failures, cursors, history IDs and dropped-history
   boundaries in exports. Mark one silent Device separately from one unreadable
   Device. Distinguish catching up from confirmed quiet.
   First increment implemented in the HTML/JSON collector and summary. Session
   totals remain unknown, graph refresh failures and receipt times are exported,
   and per-history attempts preserve the last successful page metadata and time.
   History resets, stream sequence gaps and retention boundaries now survive
   later successful reads in JSON and the coverage table. Resets rewind the
   next request to the report range. HTML/JSON now distinguish measured silent
   signal, measured signal, muted output, native playback faults and unknown
   evidence. Live validation is still required. Sample cadence and scoped join sequence numbers
   cannot establish continuity; transport reachability also remains unknown
   unless separately measured.

3. **Bound collection work.** Measure bytes, queue delay and time per read.
   First collector increment implemented. Each report allows three concurrent
   history readers. Live reads are staggered without an executor backlog, and
   graph refreshes run separately at least 30 seconds apart. Each history has
   paced successful reads and jittered failure backoff. Stop/deadline handling
   terminates CLI process groups. Exported diagnostics describe queue delay,
   read time and CLI output bytes. These limits apply per report process;
   shared admission across report/monitor readers is now enforced in the local
   Session runtime, with three diagnostic reads, two Session collections and
   at most 12 waiting callers. Remote provider cancellation remains unfinished.
   Reporting and repair now have bounded, alternating
   background queues in the gossip owner. Session state, controls and timing
   folds remain immediate; queued wire records retain full validation. Live
   latency and loss under pressure still need measurement. Join histories now use generation-aware sequence cursors
   after a complete initial download, avoiding repeated completed-event payloads. Local CLI disconnects now
   cancel read-only Session workers and linked graph/summary workers; read
   callers are monitored and pending timers are removed on exit or cancellation.
   No remote cancellation message has been added. Selected synchronous calls
   now record bounded slow-operation graph events with operation identity,
   process, start, elapsed time and queue lengths. Existing long-scheduling,
   GC and timer-lateness notices also enter the graph, without duplicate chat
   debug notices. Engine diagnostics without a complete graph equivalent remain
   available in chat. The 250 ms threshold and
   four trace rows per second per Session are initial limits. Validate against
   a live backlog before expanding call sites or tuning limits. Next proceed
   to incomplete Session-state recovery, starting from the unnamed Azure Device.
   Do not add blanket function tracing or high-volume periodic logs.
   Use bounded concurrency per origin and Device, one outstanding request per
   history, cancellation and backoff with jitter. Avoid shared periodic bursts.
   Resume from acknowledged cursors; remove redundant overlap only after proving
   mutable playback-window replacement remains correct. Read completed join
   attempts once. Stop watches when readers close. Slow collection before it
   makes control queues grow, and prioritize or shed stale bulk/repair traffic
   in `ba_gossip` so `queues.device` backlogs cannot starve ICE or Session
   state. Never call missing readings zero or healthy.

   Future design option, distributed surrogate requests. One proxy or a group
   makes a shared commitment to a contract specifying the request's result.
   The result must have the same meaning and completeness as direct execution
   under the same scope, time bounds and inclusion rules. Proxies choose how to
   execute the contract. Partitioning, delegation, paths, chunking and merging
   are internal choices. Do not prescribe their execution strategy in the
   result contract or create a separate request mechanism for groups.

   Candidate implementation ideas remain optional. A manifest can identify the
   request, proxy group and expiry, allowing newcomers to discover active work
   and send an initial summary to a group member. Deterministic assignment,
   retained source affinity, cursors and takeover can reduce repeated work.
   Every collector includes itself as a source. Merge stable Device/history
   identities without duplicate counting, preserving evidence and failures.
   Local OTP supervisors own workers; remote liveness and path recovery remain
   separate concerns. Investigate this sooner if measurements show the origin
   is the bottleneck. Normal local audio does not establish that collection
   kept up. Returning every full result to one origin may recreate the ingress
   bottleneck; summaries and on-demand details are possible contract choices.
   These are design notes, not an implemented distributed protocol.

4. **Recover incomplete Session state.** Trace why a joined Device missed the
   name and broadcasts, and why subscriptions remained searching. First repair
   increment is implemented. A deterministic test reproduced a missing-name
   offer behind 300 chat records. Settings now lead offers, other records rotate,
   and unconfirmed comparisons retry with bounded backoff. Graphs expose peer
   comparison/attempt/retry times. Validate this against a live join; the exact
   historical Azure cause remains unproven. Stream-subscription recovery and
   neighbour replacement for genuinely failed paths need further investigation.
   Examine existing
   greeting, anti-entropy and stream retry state before adding machinery,
   including join-time river sync pacing and prioritizing core Session state
   (name, privileges, active broadcasts) ahead of bulk or older records.
   Make stalled progress trigger paced targeted repair and replacement of failed
   neighbours. Separate admission, live transport, state convergence and media
   readiness. The Azure Device remained unnamed after the owner reloaded its
   page with F5. Investigate the hypothesis that it formed neighbours before
   Session state converged, then failed to repair missing records. The reload
   makes a browser rendering issue less likely but does not establish a cause.
   Do not infer missing state solely from absent audio or an unnamed
   Session: silence and default names may be legitimate. Include progress,
   last attempt and next retry in diagnostics.

5. **Reduce local data deliberately.** Start by estimating existing bytes by field
   and event family from saved captures. Keep short native continuity aggregates,
   critical errors, clock steps, join milestones, setting changes and failed
   transitions. Coalesce repeated keep/search/refusal observations into intervals
   with count, first/last time, trigger values and outcome. For stable load,
   memory, levels and clock health, trial one-second summaries with min/max/mean
   and sample count, plus immediate state-change/fault records. Retain a bounded
   high-resolution recent ring for incidents. Local recording and remote polling
   are separate controls. Query healthy summaries at a slower staggered cadence,
   and fetch detailed ranges on faults or explicit request. Preserve timestamps,
   Device/Session/history identity and the common graph structure.
   Compare old and reduced exports against known interruptions before removing
   fields. A tenfold byte reduction is a hypothesis to measure.

6. **Use the right control transport.** Inventory every gossip topic by bytes,
   scope and repair amplification. Keep replicated Session settings, privileges
   and publication records in gossip. Assess inspect requests/responses, paged
   histories, graph snapshots and stream negotiation for bounded addressed
   request/reply over existing direct-neighbour connections and routed paths.
   Check the current lanes first: do not assume every diagnostic is flooded.
   Make failure, cancellation, route expiry (including clearing stale `reply_via`
   entries on `forget_neighbour`), multi-block assembly windows (`?WITHIN_MS`),
   and duplicate handling explicit.
   TURN remains a transport fallback. Never put audio payloads into Erlang.

7. **Include Reception in the report.** Record client connection attempts,
   reconnects, presence/signalling latency and failures, direct versus TURN
   selection, and transport fallback separately. Add bounded Reception service
   summaries for connection counts, request rates, failures, queues, CPU/memory
   and relay use where available. Include source, time range and freshness.
   Collect once per service per reporting interval, not once per Device.
   Unavailable server telemetry must remain visible as unknown.
   Keep the same graph observations used for Device and Session analysis.
   Service diagnostics must not expose invitations, credentials or other
   Sessions. Reception carries joining/fallback traffic, not routine gossip
   except through TURN transport. Product reporting remains in AVOIN; reusable
   service/runtime measurements stay in BEAM-Audio.

8. **Validate in stages.** After focused checks, compare identical steady playback
   windows with no collector, one collector and two collectors. Test 16, 50, 100
   and larger Sessions only as needed. Measure command propagation, join
   milestones, recovery time, continuity, observer bytes, queue peaks, combined
   audio and gossip uplink bandwidth on high-fanout broadcasters, and report
   completeness. Test network changes and departures separately from scale.
   Explain any remaining partial convergence before declaring a Device limit.
   Keep diagnostic exports in temporary storage or an explicit visible output.
   Deployment and full scale reruns are separate from implementing these fixes.

## Phase 6

- Verify an updated iPhone on mobile data with a second Device on Wi-Fi.
  Compare time to first neighbour, ICE candidates, selected route and audio.
  Repeat across a network change. Check that the assistant can explain the
  failed attempt using its manual and the log evidence.

- Measure gossip with the same listeners and audio source during three separate
  windows of quiet playback, report collection and live graph monitoring. Read
  the saved level histories afterwards to avoid measuring the observer in the
  quiet window. Compare gossip in/out, CPU, timing jumps and missing frames.
  Check response coverage and collection time at 78 and 300 Devices.

### Stabilise playback first

1. **Explain one quiet speaker.** Use one source and two listeners. Compare
   the same stream positions before, during and after calibration, including
   failure and cancellation. Check source level before and after gain, decoded
   level, mix gain, final output meter, mute, selected route and callback gaps.
   Record which change caused each gain adjustment. Verify audible output
   separately. Unaligned meter snapshots cannot establish attenuation.
   Then add a second source and remove it. Check whether the surviving
   stream changes level, delay or loss, and whether saved settings return.
2. **Keep a local timeline.** Built: levels, volume, output, delays, playback,
   queues, processors, memory and network, kept in each Device and collected by
   [`beamaudio report`](../src/cli/README.md#session-report-for-a-time-range).
   Left: check the overhead with collection on and off. Older rows are dropped,
   not aggregated; decide after a long Session whether that is enough.
3. **Measure continuity under load.** Separate primary changes
   (`primary_changes`) from individual packets rescued by a standby
   (`standby_recovered`). Count attempted promotions, successes before the
   playback deadline, failures, recovery time and audible gaps. Report raw
   packet loss, retries, late arrivals and missing output frames separately.
   Target zero loss in clean tests. Inject loss separately to verify recovery.
4. **Measure before tuning.** Repeat with one and multiple simultaneous
   sources, direct paths and increasing relay depth in large Sessions.
   Compare per-stream median and p95 capture-to-playback delay, scheduling
   error, bandwidth and loss. Separate network, relay queue, buffering and
   hardware delay. Compare like-for-like latency at the same audio quality.
   Time join to first live neighbour and first audio. Remove many neighbours
   together, both gracefully and abruptly. Measure time to replace dead
   neighbours and restore playback. Prioritise slow recovery before faster joins.
5. **Idle playback proposal.** After five continuous minutes below a tested
   silence threshold on all subscribed sources, close the speaker and release
   subscriptions. Keep the Session connected. Signal resumed activity over
   existing control paths without requiring another On Air action. Restore
   only previously interested listeners. Respect manual stops and mute.
   Test background battery use, quiet passages, first audio after wake,
   idle sender traffic and continued forwarding for downstream listeners.

### Calibration controller

The owner verified the volume and calibration changes on real Devices.
A playback-only participant passed in a simulated room
(`cli-calibration-playback-integration.py`). Next verify one on real Devices. Check that
it plays its slots without recording, planning or changing its saved delay.
Then move the controller and tests per the [migration plan](../../AVOIN/docs/Shared/CALIBRATION-MOVE.md).

### Next: the big test

Phones, the ThinkPad, the Mac and the Azure lab in one test Session, with every
Device on the current build and `beamaudio report --ui` running throughout.

- **Gossip lanes** ([DESIGN](DESIGN.md) section 9, point 13). Does a queue keep
  growing? If the Device lane's does, check signatures in parallel. If
  `ba_session`'s does, give neighbours a process of their own. If another
  lane's does, bound it. Change none of these without that evidence.
- **Response time at the start.** Late packets and gaps on three Devices seemed
  to end when it rose to 941 ms. See whether it starts too short.
- **ThinkPad.** Is its output reported as `virtual`, and is the 700 ms of delay
  inside the output?
- **Speaker button** on the Mac while it is alone on air.
- **The report itself** with many Devices and for hours, and its own traffic.

### Measurement work after the first level history

- Verify report and meter coverage against a known roster at 16, 100 and
  204 Devices plus an Inspector. Measure collection overhead and retries.
  Consider property selection and short renewable leases for large graphs.
- Verify join timing against live connected neighbour counts, especially
  after mass departures and rejoining. Compare overlapping subsets with
  the whole Session using the same join graph reduction. Correlate delays
  with timestamped Device actions and level history.
- Verify stream decision graphs against live interruptions. Compare the
  logged stall threshold, promotion request, native source change and
  playback evidence with the independent native interruption checks.
  Test a shared stall and a lost primary with and without a standby.
  Measure collection cost under load. Avoid full gossip capture.
- Measure source activation to first output per listener for broadcast and
  microphone (goal 1–5 seconds). Check level changes across Devices.
  Report unknowns separately from failures and chart exported data offline.

### Release checks

The Linux publish jobs of both repositories pass. Verify the bundled UI on a VM.
Keep product plans for outgoing input levels and local feedback protection
in the product repository.

Verify Silence in a private Session with updated Devices and low volume.
Check selective stops, a relayed listener with buffered audio, manual restart
and a Basic receiver. Measure stop latency and delivery under load before
relying on it at an event.

After rebuilding, compare two graph reports from an active updated Device
and check that a silent Inspector follows broadcast start and stop. If Windows
missing frames increase again, correlate native trace incidents with late
packets, output callback gaps and playback repositioning on that receiver.

After the next build, verify the compiled macOS Keychain helper with
`beamaudio ai status`. Check cancellation with a queued message and
compare private CLI and Chat error summaries. Verify a stopped recording
exports multiple pages with `beamaudio measure read DEVICE --all-pages`.

Next assistant check: sign in with `beamaudio ai login`, confirm the same
account in the local Main page, and ask about an actual speaker incident
in a joined Session. Check both approved and denied Inspect requests.
Compare gossip delivery on a larger graph before drawing performance conclusions.

Next manual checks in AVOIN: switch presets and individual permissions,
compare Device menus in Devices and Graph, and verify Windows lists only
supported AI providers. Confirm Basic warns at 55 minutes and pauses at 60
even if a second background event arrives.

### Done 2026-12-23: the split into BEAM Audio and AVOIN

The boundary is settled. BEAM Audio is the open runtime and works alone; AVOIN
is the product on top of it ([details](../../AVOIN/docs/index.md)).
The owner built and ran the apps, Windows included: calibration worked and all
Devices played well together. Not reported separately: a Device with only a
speaker, Basic in the packaged apps, and Automatic's handover in them.

One leftover is ordinary work now: the assistant is still in this repository. (Windows'
`Start Web UI.cmd` starts the product application since 2026-12-25; not yet confirmed there.)

The old name OpenSound remains only in identifiers that hold saved data: the
Mac app's bundle ID, the Keychain services, the `org.opensound.beamaudio` data folders,
Windows' `OpenSound-AI` credentials and the CLI's fallback to an old default
Device. Changing them would give installed apps a new identity and new
permissions. The iPhone app has its final ID, `audio.avoin.app`
(2026-12-23). Decide on the rest before their first public release.

### Wanted next in sound

From the owner after that test: synchronization could be more accurate, and
calibration faster and smarter. Measure first what limits each today.

**Smooth transitions in every speaker** (owner, 2026-12-23, not started). An hour with an
iPhone on mobile data and Bluetooth headphones: a few gaps of 1-2 s in the first 20
minutes, and each change of the Response time was heard as an abrupt jump in the song.
No gliding between Response times: each Device fades whenever a stream starts, stops,
moves or breaks. This is work for the local audio engine only, not the protocol.

What it does today (`playback/playback.cpp`): 20 ms fades, and a crossfade of at most 100 ms
when the song skips forward. To improve:

- Longer fades that sound like a transition, tuned by ear; the crossfade needs the old
  position's sound still in the buffer.
- A longer Response time fades out, stays silent for the whole difference and
  continues. Some of the gaps heard may be this silence; check before changing it.
- Missing packets become silence block by block in `read_ring`. Check that the edges
  fade as `AUDIO_ENGINE.md` says; no fade was found there.
- Fades hide the edges of a gap, not the gap. Find what caused the long ones.

**A delay for each speaker** (owner, 2026-12-26): implemented, not checked on real Devices. See
[PROGRESS](PROGRESS.md). To check: calibrate with a Bluetooth speaker on, switch it off and on
again, on a Mac and on an iPhone.

- The delays are kept per Session, not in the Device's settings as first planned: a round measures
  them against its own median Device, so the same speaker has another value in another Session.
- An output that was away in the latest round keeps the delay of an earlier one, measured against
  that round's median Device.
- Each microphone's delay is worked out in a round but neither saved nor used.

**Who may set the Session's volume** (owner, 2026-12-25, not started). Today anyone in the
Session may, over its whole range. Later it is a right: guests may play in a Session, like
customers in a restaurant, without controlling how loud it is.

- With admin rights: 0 to 100 %.
- On air only: 15 to 85 %. A knob beyond that sets the nearest limit.
- Some Devices on air may not set the volume at all.

### Towards a release

In this order; each is its own step. Details are in AVOIN's
[service plan](../../AVOIN/docs/SUBSCRIPTIONS.md).

1. Agree on the customer service, prices and notices. Agreed so far: no accounts or
   payments of our own; the store proves Pro. Notices are drafted; open points remain.
2. Confirm the providers, then write short introductions: AVOIN's on its product
   page, BEAM Audio's on its own [GitHub page](https://thxmuffe.github.io/BEAM-Audio/),
   which the product page links to.
3. Decide the product's name, domain and final bundle IDs, before anyone else
   installs the apps. Move the test Devices to a new Session.
4. Subscriptions (they work in Xcode's simulated store)
   tested in TestFlight and one real App Store purchase.
5. Release checks: the relay's log and its final host, encryption export answer,
   libdwarf's LGPL terms in the macOS and Linux engines.
6. Problem reports from the app (below), before a wider test group.
7. Google Play. There is no Android app yet, only the runtime build; the app, its
   audio adapter and Play Billing come first.

Later: continuous calibration, Ultra, Session recording.

### Version, always in view

Decided by the owner, 2026-12-23. Every tool and app shows its version clearly;
this is part of making the system transparent. The number stays 0.<commits> and
may become 1 when release is near. BEAM Audio counts its own commits and AVOIN
counts both repositories'.

The version is for people to read. By default nothing decides on it: a Device
answers a message or it does not, and why does not matter. Messages stay
backward compatible, and Devices comply voluntarily. A Session that asks for a
minimum version is a possible later option, not planned work.

Two gaps remain. Reception on Render shows the deployed commit, not 0.<commits>,
because its container has no Git history. An iPhone build started in Xcode has
0.1.0 in iOS Settings; its Home page is right.

Check on Windows that AVOIN.exe builds and its file properties show the version.

The master `device.config` sets Custom with both automation switches on. The
apps bundle it, and AVOIN's Basic build adds Strict to its own copy. The
owner's saved Session is in `device.local.config`, which Git ignores. Builds
other than Basic and the SDK packages add it, so do not give those to others.
Start a new Session for the test Devices and stop using the old one.

On the next Linux deployment, check a fresh Device's calibration policies
and review saved settings separately on existing VMs.

Updated 2026-12-23. See [progress and validation](PROGRESS.md) for completed
work, [design](DESIGN.md) for the architecture and [CLI usage](../src/cli/README.md)
for reproducible checks.

## Portable modules, adapters and Reception

Validate the common OTP 29 modules and each platform adapter on clean
GitHub runners. Complete Android native audio and embedding before claiming
Android playback. Keep deployment and VM management in the product checkout.

Reserve Reception for introductions and recovery when peer paths fail.
Review persistent WebSockets, TURN credential renewal and addressed control
fallbacks against the [join-only proposal](PROTOCOLS.md). Ordinary gossip
stays on neighbour paths, including TURN paths where necessary. Keep the
existing Render endpoint unchanged during this work.

## Standalone core and product builds — proposed 2026-12-23

Keep the existing audio validation work below. The minimal browser UI is staged
with the Cowboy service.
Verify create, join, share, manual approval and playback without a sibling
checkout. Move integration checks that still require product assets with their features.

Keep Stream Builder, native media, timing, manual controls, measurement,
consent and protocol participation usable independently. Extract automatic
controllers only after the extended product build works. Verify the macOS
product starts with its new release before changing Response time. Keep CLI
diagnostics and Inspect here. The Space split below stays deferred until then.

Extend [protocol descriptions](protocols/) with implementation-independent
examples. Provide a reproducible local speaker-delay example using the
existing sweep measurement, known synthetic timing, a no-detection case
and a reversible manual correction.

## Network and Session operations

[Layer split completed](PROGRESS.md). Next live check on the next build
is to rejoin a Session and confirm Reception reconnect, direct paths,
chat and rename propagation after a network change.

## Process ownership — 2026-12-22

[Device audio ownership](OTP_OWNERSHIP.md) and Session isolation are
implemented. Rebuild Erlang and the native engine together. Next, play
distinct content in two real tabs at 150 and 3000 ms. Close each in turn
and verify the other remains audible, on time and connected. Check shared
microphone consent, hardware route changes and recovery on mobile.
Calibrate each Session separately with exclusive audio access. Set a different
role and position for each, reopen both in new tabs, and verify that the
saved model contributions and timing return. Verify peer updates after
rejoining. Role-based DSP and hardware-route-specific delay remain open.

## Code structure: smaller parts, gradually (agreed 2026-12-21)

Target: BEAM Audio built from parts that can each be read alone and later
become their own OTP applications, joined in one release:

| Part | Owns |
|---|---|
| **base** | settings, configuration, encoding, signing helpers, scope |
| **time** | UTC, SNTP and clock mapping |
| **network** | ICE paths, local IP, network changes and Reception clients |
| **session** | neighbour policy, gossip, joining and leaving, chat, requests and Session operations |
| **streams** | subscriptions, publications, stream setup and routing, Response time; payload-agnostic in the end |
| **audio** | the engine host, capture and playback, calibration, synth and analysis, later the 3D field |
| **device** | wires the parts together on one Device: state, label, monitoring |
| **assistant** | the AI client: reads and acts through gossip like any client |
| **edge** | the Device API, CLI, web app, platform glue |

A part calls only itself and the parts above it in this table, never
below. Steps, each with unchanged behaviour and passing tests, reviewed one
at a time:

1. **Folders match the parts** (moves only). *Done 2026-12-21, unit tests
   pass; awaiting the owner's build.* The layer check reads a module's part
   from its folder, so the hand-kept list is gone and no module can be
   outside a part. Known upward calls relisted against the parts: 36.
2. **Remove upward calls, group by group.** *Done for now (continued in
   step 3, below): 36 → 15
   (2026-12-21). Lower parts announce changes with `ba_published_state`
   events; parts above the session own their gossip records
   (`ba_gossip_owners`); the Response time setting is the session part's
   (`ba_response_setting`), measuring and Automatic stay in streams;
   `ba_rating` is streams; the Device API hands `ba_measurement_sources` to
   `ba_measurements`. Left: streams → engine (3, step 5); the local graph's
   connection snapshot, diagnostics and inspection reads, the monitor's
   collection answers, the delay watch's summaries, device permission and
   `ba_sessions` → API (step 3, splitting those modules by job).* (36 after step 1; 32 against the
   old layers, where neighbours and gossip calling each other counted and
   streams calling the engine did not):
   - streams calling the audio engine (4): step 5's payload interface;
   - lower parts tell the Device about changes by publishing events
     instead of calling up (11);
   - neighbours and gossip calling each other is fine inside session (6);
   - views assembled in the part that owns them (8);
   - gossip record kinds registered by the part that owns them, instead of
     a fixed table in `ba_gossip_record` (3); calibration and Response time
     records then live with their owners;
   - the rest one by one: the engine posting to Chat, the clock calling
     Response time, `ba_sessions` calling the Device API (4).
3. **Split by job.** *First part done 2026-12-21: upward calls 15 → 4, all
   streams → engine (step 5). The local graph is only the published-state
   store (base); the connection report is built on read by
   `ba_connection_map`. The delay Watch sends summaries to whoever asked.
   Device permission is session (broadcast needs the on-air privilege);
   revocation is config's. The Device chooses, by application environment,
   what answers collections (`session_reports`: `ba_monitor`) and private
   reads (`private_reads`: `ba_inspection`); `ba_sessions` is handed the
   Device API by its supervisor. Second part done 2026-12-21:* the speaker
   steps are `ba_speaker` (received streams and an on-air Device's own
   broadcast play the same way); the synth's start and timing are
   `ba_synth`'s; the stream receiver is three parts (below);
   `ba_gossip` keeps the state and hands work to `ba_gossip_river` (records
   everyone keeps), `ba_gossip_send` (one Device, all neighbours, relay,
   Reception), `ba_gossip_seal` (who may read it; signing stays with the
   record rules: who said it) and `ba_gossip_heard` (counters, last heard);
   CLI-only measurement and test commands are `ba_maintenance_api`. *Still to
   do:*
   - done 2026-12-21: the receiver is `ba_stream_host` (the process and
     the state of this Device's streams: publications, offers, contracts,
     the published view), `ba_stream_builder` (sets up and tears down
     streams and connections, on both sides; the only part that starts
     media workers or talks to the audio engine) and `ba_stream_routing`
     (decides: searches through neighbours, chooses the playing connection
     and the standby, defers, retries, promotes). Calls go one way: host →
     routing → builder, host → builder. A relay is a listener and a
     provider at once; the listener's steps are the same either way.
     Then the rest of the setup and teardown moved from the host to the
     builder: which connection a worker carries, the engine's endpoint
     signals, connection info, playback on and off, following a pause,
     closing on a rebound source or an ended contract.
   - done 2026-12-21: incident records are `ba_trace` (base: the format,
     where incidents go, who writes the periodic summary);
     `ba_audio_trace` (audio diagnostics) samples the engine's report and
     writes the audio summary, registered at start, so Session chat no
     longer reads audio state. The MCP adapter is `src/assistant/mcp`.
   - native, first cut done 2026-12-21: `engine.cpp`'s command dispatch is
     four areas (engine and clock, measurement, streams, diagnostics) and
     the measurement's analysis is `measurement_analysis.h`. Still to do:
     the rest of `local_measurement.h` (schedule, recording checks, output
     switching), built and tested on every platform together.
4. **Protocols written down:** joining, stream setup, the calibration round:
   the steps and who sends what, one short page each.
   *Done 2026-12-21:* [docs/protocols](protocols/), linked from PROTOCOLS.md.
5. **Streams payload-agnostic.** *Done 2026-12-21.* Streams talk to what
   they carry (the audio engine now, video later) only through
   `ba_stream_payload`. The Device names the module in its application
   environment (`stream_payload`: `ba_audio_payload`), so the layer check
   finds no upward calls. Its callbacks start media workers, keep the
   output open, measure delays, give the calibration correction, failover
   progress and the broadcast source. Its header lists the messages a media
   worker sends the stream host (`media_signal`, `media_transport`,
   `media_input`, `media_fresh`, …).
   - Stream ideas lost their audio names: `standbys`, the `subscribe`
     contract, `ba_stream_route` (which connection plays) and
     `ba_stream_ice` (ICE config in network). Keep discovery and recovery
     independent of `ba_stream_routing_optimizer`. Next, measure duplicate
     coverage and standby promotion under live load before changing policy.
   - Messages that crossed layers by name are events now. The clock notifies
     `clock_ready` and the host subscribes. Gossip replays any topic prefix
     on request.
   - Decided: failover between connections (`ba_stream_routing`,
     `flow:`/`observation:`) stays in streams, since video needs the same.
     The payload reports stalls and duplicates.
   - Kept, because they're saved or shown: the `channel` profile, the
     `audio_subscriptions` store, `mix_ready` in the view, and the engine's
     event tag `{ba_audio_engine,…}`.
6. **Parts become OTP applications**, session first. *Held* (2026-12-21)
   until a build needs to ship without a part (a relay without audio, an
   App Store build without the assistant, video). Folders and the layer check
   keep the boundaries until then; separate applications would cost build,
   release and start-order work on every platform for no visible gain yet.
   - *Done 2026-12-21:* streams have their own supervisor, `ba_streams_sup`,
     started on demand in the Session runtime before `ba_audio_sup`. Before,
     the stream host was `ba_audio_sup`'s first child under `rest_for_one`:
     a host restart stopped all of audio, and streams lived in audio's tree.
     Now either restarts alone; media workers already stop with their owner.
   - Found for the split: `ba_session_runtime_sup` (session) starts
     `ba_response_time`, `ba_rating` (streams), `ba_playback_control`
     (audio) and `ba_device_facts` (device) as its own children. Start specs are not
     calls, so the layer check does not see them; each part would start its
     processes itself.

**Naming**, done 2026-12-21: gossip delivery is `river` (every node),
`neighbours` (one hop), `path` (one Device, direct or relayed), `setup` and
`introduction`, defined once in `ba_gossip_record`. Who a record is about
stays its subject, and who may read it, its seal. Wire frame names are
unchanged. CLI-only commands are `ba_maintenance_api`.

**Left of the clean-up:** the rest of `local_measurement.h` (native: build
and test on every platform together), and the application split (step 6,
held).

Gemini's remaining notes (below, "Later") are done inside steps 2 and 3.

**Polish, for reading** (2026-12-21, one step at a time):
1. done 2026-12-22: the Device API is one table (`ba_device_api:commands/0`
   and `ba_maintenance_api:commands/0`): each command once, with who may
   send it (`window`, `host`, `owner`), read or action, what it does and its
   parameters. The bridges' gates, the CLI and the /ai assistant's index
   come from it; methods are atoms past the edge; handlers follow in the
   table's order.
2. done 2026-12-22: gossip's public face. `ba_gossip` is the front the
   rest of the system calls (330 lines, was 679), grouped as records this
   Device makes, kept promises, reads, and membership's calls; the process
   holds the state. The parts: `ba_gossip_table` (records held, reads from
   any process), `ba_gossip_receive` (what arrives), `ba_gossip_introduction`
   (neighbour searches), `ba_gossip_promises` (not kept, renewed, lapsed);
   own records saved to disk joined `ba_gossip_store`. `response_setting/2`
   became the general `observe/4` (a chosen revision). *Left:* the response
   setting itself is still Session membership's (`ba_session_records`,
   `ba_response_setting`); moving it to streams is its own step.
3. A shared helper for the CLI integration tests, so each reads as its
   scenario.
4. The CLI Monitor: collecting apart from drawing.

## Private assistant in native AVOIN Chat

In the rebuilt native app, verify a one-off question stays private and
does not start listening. Try `/ai public` and confirm only subsequent
answers appear on a second Device with debug off. Return to `/ai private`.
Start listening with `/ai`, compare calibration answers and Device names
with Space, then verify `/ai stop` ends listening and sharing.
Check local Ollama separately with `/ai models`.
Next manual check — rebuild the Mac app and try `/ai login`, a question,
`/ai devices`, an approved and a declined `/ai inspect 1`, then `/ai logout`.
Confirm a second Device receives no private lines. Check browser return on
iPhone separately. Confirm private app eligibility before distribution.
OpenRouter and Ollama now run in the Device for every app (ba_assistant,
reached through ba_bridge's `assistant` method or Windows `/api/ai`). Hosts
keep only the key (Keychain, Credential Manager) and open the browser.
Every app now uses ba_chatgpt for ChatGPT plan sign-in, refresh, models and
Responses. Next manual check on Mac and iPhone after rebuilding: `/ai status`
shows the account that was signed in before, then `/ai logout`,
`/ai login chatgpt`, a question and a long question that uses tools.
Next manual check on Windows: `/ai login chatgpt`, a question, model selection
and logout after rebuilding and restarting. Next manual
check on Mac, iPhone and Windows — rebuild, type `/ai`, complete OpenRouter
sign-in, ask a question, then `/ai status`, `/ai models` and `/ai logout`.
On iPhone also check that sign-in completes after returning from the browser.

## Web UI and Monitor

Next manual check — open Start Web UI.command during audio playback on an
updated CLI Device and confirm closing Monitor leaves playback uninterrupted.

## Now

### Five simultaneous broadcasts — 2026-12-20

**Earlier hardware readings were taken on a congested network.** On
2026-12-20 the owner's Mac was on 2.4 GHz Wi-Fi while streaming Bluetooth to
the Klipsch speakers; one radio serves both. Pings to the router averaged
2540 ms with 10% loss, 121 ms with the Klipsch disconnected, and 4.5 ms on
5 GHz with the Klipsch connected. The Response time near 4.7 s and the
unexplained Fast peaks of the physical Session likely came from this. Run
every hardware check below on 5 GHz, and record each Device's Wi-Fi band and
router ping with the result. Devices that stream Bluetooth (the Mac, the
iPhone 12 mini) must use 5 GHz.

**Resume with the physical Session.** Rebuild the native engine and Erlang
runtime together on all participating Devices. Start four broadcasts, add
the fifth, then switch from a fixed 150 ms to Fast. Compare readings
before and after each change and again after Fast settles. Listen for
interruptions at both transitions. The 60 ms loopback result is a reference
only. Hardware may need a larger budget.

1. **Implemented and tested locally.** Bound recovery across sequence wrap,
   report a silent selected connection to standby routing, and separate
   media freshness from playback deadlines. Discard old measurement windows
   on explicit automatic recalibration.
2. **Route stability implemented and tested locally.** Keep the
   [decision steps](../src/cli/README.md#when-a-primary-goes-quiet) together
   in `ba_stream_routing`. Reproduce the same shared and isolated gaps
   when tuning the policy. **Next on hardware**, rebuild the runtime and
   native engine together. Compare `route_decisions` with actual primary
   changes and any reset of `source_since_ns` during a new broadcast.
   Verify failover without rebuilding unrelated streams. Track
   arrival, authentication, decode and playback progress separately on
   Mac Web → ThinkPad. An open connection alone does not establish health.
3. **Fast spike filtering and recovery tested locally.** Repeat on mixed
   hardware with updated listeners and writer. If Fast climbs again, compare
   the writer's slowest fresh mean with each listener's raw stream windows,
   output lead and capture timestamps. Check audibility of the reposition
   when lowering the budget. The original peaks were most likely the 2.4 GHz
   congestion above; check whether any remain on 5 GHz.
4. If the earlier apparent receiver restart recurs, compare connection
   attempt IDs and stream incarnations. Keep acoustic output correction
   separate from the Session presentation budget.
5. **Output latency: traced, and corrected from rounds (2026-12-20, CLI
   and unit tests only).** What each platform adds before Session time:
   macOS, CoreAudio's device latency, safety offset and stream latency;
   iOS, `AVAudioSession.outputLatency` (re-read on route changes); Windows,
   the WASAPI audio clock's play position, with no stream latency added.
   Bluetooth is where these reports are least reliable. Normal playback then
   adds a Device hardware correction and a Session alignment. Sweeps
   bypass both. Each Session saves its own measured offset against the
   round median minus the hardware baseline at measurement time.
   **Next on hardware** compare simultaneous playback against one microphone.
   A repeated uncorrected sweep should reproduce the original offset.
   A separate speaker is assumed only to be within 15 m; with fewer than 4
   microphones at least 0.3 m apart its lateness is a range, and it is taken to
   be 2.5 m from the nearest microphone (2.9 ms off per metre that is wrong). First hardware round, 2026-12-20: only 3
   microphone positions (the 12 mini's own speaker, after the silent-slot
   switch, was heard by no one, at 423/733 ms by itself), so all three
   Bluetooth speakers were ranges, 150-250 ms late, and none was corrected.
   Cause found 2026-12-21: the switched sweeps used the session's rate, not
   the output unit's (9% slow); fixed, to verify on hardware. Positive corrections use Response time margin.
6. **Next: timing bursts while on air** (agreed for 2026-12-23). Measured on 5 GHz with all five
   Devices on air (2026-12-20): Response time 695 ms, streams arriving with
   about 5 ms jitter and no missing or late frames, yet the speakers heard
   20–50 ms apart. The network is not the cause: each output's own latency
   (Bluetooth, device buffers) is not yet compensated. While Devices are on
   air, mix short, quiet bursts into each speaker's output at scheduled
   Session times, one output at a time, and have every microphone record
   around them. Each burst's arrival gives that output's actual playout
   offset during real playback, which the silent calibration round cannot
   (it pauses normal audio and other routes). Use known bursts (chirps or
   noise codes) that are detectable under music; repeat slowly so the
   offsets stay current, and apply them per mono output only after measuring
   residual errors. This replaces the earlier `/sync` idea.
   *Status 2026-12-21:* a calibration round now corrects each Device's
   playback output (applied, or estimated for a Bluetooth
   speaker that cannot be placed); by ear the Session plays in good sync.
   Bursts come next, to keep it so as delays drift. Signal choices:
   [Acoustic calibration signals](../../AVOIN/docs/Shared/CALIBRATION-SIGNALS.md). Order:
   1. **River.** A seeded river (band-limited noise, slow swells, rising
      bubble chirps) in `signals.h`, one seed per Device. All Devices flow
      at once and quietly; every microphone separates them by
      cross-correlation (PHAT-weighted, about 1 s windows), so no slots.
      First as a standalone test: measure arrival accuracy against a sweep
      round, then as an ambient or idle "listening" sound.
   2. **Short chirp fallback.** A 20-50 ms sweep in 1-10 kHz, a distinct
      shape per Device ("sonar ping"; later "birdsong"), mixed quietly into
      playback at scheduled Session times.
   3. Later: a spread-spectrum watermark under the music, if it survives
      Bluetooth codecs.
7. **Proposed: calibrating to broadcast.** Use what is on air as the test
   signal: every Device already has the stream it plays, so its microphone
   can correlate what it hears against it and report arrival offsets, with
   no added sound. All speakers play the same signal, so the correlation
   shows one peak per speaker but not whose peak it is: it measures the
   spread (how far apart the speakers are, as heard there), not which Device
   is late. Attributing peaks needs each Device's output to differ slightly
   (a quiet per-Device code mixed in, which is what the bursts are) or one
   Device at a time briefly changed. First step: report the spread as a
   live sync-quality reading, and use bursts to say which Device to correct.

### Acoustic calibration and physical positions

1. **Local measurement.** Keep `beamaudio calibrate` as a standalone
   diagnostic. A Mac stereo sweep with one microphone was heard and detected.
2. **Neighbour round.** Chat `/calibrate` calibrates the typing Device's
   neighbour group, with no leader. Every member adds its ready time to the
   round's stack, or 0 outputs to count itself out; the first Device holding
   the complete stack tells its neighbours the start. Records go one hop, so
   overlapping neighbour groups never block each other. Every member records
   the entire schedule, including its own sweeps. A join alone never starts
   a measurement. Expanding a round beyond one neighbour group is open.
   Rounds with Mac, Mac Web and both iPhones played all 8 outputs and both
   Mac identities detected them, but neither iPhone reported its own result.
   Failures now reach neighbours' Chat; read the iPhones' reasons after the
   next deployment. Session results now stay in memory, which removes one
   suspected cause, the iOS save path `$HOME/.beamaudio`.
   Check that normal audio resumes and compare detections with known paths.
3. **Two-way pairs.** Combine per-Device results by round ID. With every
   Device both playing and recording, d = c/2 · (t_AB + t_BA − t_AA − t_BB)
   cancels clock offsets and latencies
   ([BeepBeep](https://www.microsoft.com/en-us/research/publication/beepbeep-a-high-accuracy-acoustic-ranging-system-using-cots-mobile-devices/)).
   Speakers without a microphone and microphones without a speaker each add
   an unknown latency. Account for speaker/mic separation and sample clock
   drift. Mac and Mac Web share one microphone and one pair of speakers:
   treat them as one position. Check several distances against a tape measure.

### Speaker layout

AVOIN owns the [geometry and renderer](../../AVOIN/src/avoin/speaker_layout/).
The separate BEAM Space project is retired. The existing #space link opens
Speaker layout. BEAM Audio still runs the measurement rounds.

1. **Frequency response in Session rounds.** Done: the engine's Session
   analysis reports the same 1/3-octave bands and strongest reflection as the
   local measurement (shared in `native/analysis/response.h`), and Speaker layout draws them for every Device. Measurements only; applying corrections
   is a separate decision.
2. **Physical model.** Parts 1 and 2 are done, in AVOIN's
   `speaker-layout.mjs`. Each member's "finished" record carries its detected
   arrivals ([slot, µs, dB]); a round's result lists them under `peers`.
   The view places Devices from two-way distances (multidimensional scaling;
   this Device at the centre, the lowest other ID ahead), then every mono
   output and microphone from all arrivals with per-Device output and input
   offsets (damped least squares), each point's uncertainty shown on its
   Device. There is no listener point. Devices that hear only each other
   form an island set apart; one without two-way data waits on an outer
   ring, assumed. Limits: per-point positions need about five or more
   Devices in 3D (four in a plane); fewer stay "approximate", held near
   their Device. Expect a mirror ambiguity. Still open: verify on physical
   Devices; check that Devices derive the same map; the "unlocated" tray for a Device nobody heard;
   absolute positions (below).
   **Goal: absolute Earth coordinates (owner, 2026-12-23).** A Device's place
   should be a real, saved one (latitude, longitude, height), not relative to
   an arbitrary Device. Sound gives the distances between Devices to
   centimetres; an outside reference fixes where that shape lies on Earth.
   - One Device's GPS fix gives the shape its place, but not its rotation. That
     needs a compass heading, or fixes from Devices far enough apart. A fix is
     often metres off, more indoors: average many, and never let it change the
     distances sound measured.
   - A mirror image fits the distances equally well: the heading or a third
     known point must decide it. Gravity gives up and down.
   - A location is private: it needs the user's own permission, and sharing it
     with the Session is a separate choice.
   - Each Device saves its absolute place. A partial round already updates only
     timing and leaves the map alone.
   The physical model seeds an independently editable, saved logical model.
   Recalibration must preserve user edits.

## Pending network work

### Several Sessions at once — found 2026-12-23, not started

1. **Reconnect loop.** A Device can set up one direct path again about every 6 s, asking
   the relay for a port each time and being refused (Mac Web, 00:31 to at least 00:36; similar
   bursts on 14, 20 and 22 December, some with one Session). What keeps it going is not
   known. Reproduce it in a test, end it after one round with growing pauses, and log the
   Device and Session (`ba_direct_path`).
2. **Send each broadcast once per Device.** Every Session has its own copy of the audio
   and its own connections. Sharing both per pair of Devices cuts the traffic and the
   doubled sound. Each Session has its own Response time and encryption, so design first.
3. **Find the limit.** Add one Session or open microphone at a time, first with nobody on
   air, and watch the router.
4. **Small:** "Stream setup … not sent: function_clause" when the network changes during
   setup; `beamaudio` loses a running Device after a failed second start removes its entry,
   and shows no traffic per Device.

**Prevent relay loops during route changes and standby promotion.** In the
[100-Device diagnostic](PROGRESS.md#primary-tracking-and-route-repair--2026-12-14)
all 99 primary chains reached the source. Of 97 listeners with held inputs,
10 had a standby chain through the listener itself. That snapshot does not
prove that packets circulated. The suspected loop during Azure shutdown
also remains unconfirmed.

1. Trace how a provider updates its advertised path when its primary changes.
   Check what the listener knows before accepting or promoting a standby.
2. Reproduce the smallest case where a downstream relay becomes an upstream
   candidate. Account for delayed path updates and simultaneous promotions.
3. Enforce the invariant that a stream cannot return to a Device already on
   its upstream path. Establish whether the existing [path checks](DESIGN.md#65-backup-paths-and-relaying)
   cover the transition as well as the settled route.

A shared upstream relay reduces redundancy. An extra hop may increase delay.
Neither alone is a loop.

## Next product direction for discussion

### Session rules and a welcome — idea, 2026-12-22

A Session keeps its rules as a permanent gossip record (preferred), or as metadata in the
`beamaudio:` link: for example Friendly settings, a volume, which approvals it needs. A Device
that joins gets a welcome popup: what this Session is, and what its user should do. The
requests behind `/friendly`, `/volume` and `/config` (`ba_config_request`) would apply them.

### Forget, Kick, Ban and who the user is — proposed 2026-12-22, not started

**What exists.** The Device ID is a public key (Ed25519), made once per Device, and
every record is signed with it. A ban is therefore already against a signing key, not
a name. It is one `ban` record per Device in the Session's river: it never expires, new
Devices get it from their peers, and the banned Device leaves and forgets the link.
There is no Kick. A Device can also exclude another for itself (`ba_exclusions`), but
the app has no button for it and the list is lost at a restart.

| Action | Who may | Meaning | Undone by |
| --- | --- | --- | --- |
| Forget | anyone | only this Device drops it; it may come back at once | itself |
| Kick | `ban` right | it leaves and forgets the link; everyone else drops it | a new invitation |
| Session ban | `ban` right | everyone in this Session refuses its key | anyone with the `ban` right |
| Banned by me | anyone | this Device refuses its key in every Session | only this Device |

**Where bans live.** On the Devices; no online service. Session bans stay in that
Session's river. "Banned by me" is one permanent list per Device, for all its Sessions,
and is never sent as a global ban: otherwise one person could lock another out
everywhere, and nobody would have the authority to settle it. A Device with the `ban`
right may apply its own list to a Session as ordinary Session bans.

**The limit.** Keys are free: whoever has the link can make a new key and rejoin. A ban
stops a Device; only a new link stops a person.

**Steps, each useful alone:**

1. **Check the `ban` right.** Rights are promises nobody checks today, so a modified app
   can ban anyone. The Session ID already contains the creator's key, so the check can
   start there: a ban counts if the creator signed it, or a Device whose right leads
   back to the creator through signed `privilege:` answers. To design: rights taken back
   later, and answers a new Device has not received yet. This changes the rule that the
   invitation is the only boundary, for `ban` first; `grant` must be checked with it,
   because it gives `ban`.
2. **Kick.** A one-time signed record about the Device, checked as in step 1. It leaves
   and forgets the link, as after a ban, but no lasting refusal stays. The others drop
   it and refuse it for a short time, so that neighbour repair does not bring it back
   at once.
3. **Banned by me.** Build on `ba_exclusions`: one saved list for all Sessions, a button
   and an undo in the app.
4. **New link with a ban (optional).** Change the link's secret and keep the Session ID.
   Send the new secret to each remaining Device, encrypted for that Device. The keys
   that seal messages and admit joiners follow from the secret, so the old link stops
   working. To design: Devices that were offline, two changes at once, and old
   invitations that friends still hold.

**Users, later.** The OS gives no usable identity: a verified Apple or Microsoft account
needs a sign-in, and a local user name can be faked and is private. Instead, a user key
could sign the keys of all that user's Devices, so one ban covers them, for example the
Mac app and Mac Web. The hard part is getting that key onto each Device, for example
by pairing. A new user key is as free as a new Device key, so step 4 is still needed.
Wait until banning Devices one by one is a real nuisance.

**Tests:** a ban without the right is ignored; a kicked Device returns with a new
invitation and not by itself; "Banned by me" holds in a second Session and after a
restart; after a new link, the old one neither joins nor reads messages.

### Synth and DSP processes — agreed direction, 2026-12-17

Every Device keeps receiving the same input as today. Object audio and
distributed rendering come later.

**Agreed.**
- All sound generation moves out of the audio engine into a **synth**
  process. Today the 440 Hz test tone is written three times, once per
  platform shell (macOS, Windows, Linux); it becomes one generator.
- A **DSP** process is the interface to existing plug-ins: it receives a
  stream, runs a plug-in with parameters for this speaker and returns the
  result. Each Device later makes its own 3D from the original stereo.
- Synth, DSP and Monitor are **internal processes of the Device**, like the
  audio engine. The Device is in the Session and talks to them; they do not
  appear as Devices and take no part in gossip.
- The Device keeps **one audio engine**, the only part that touches the
  sound device.
- **Started only when needed**, never at startup: the synth when a capture
  uses it, the DSP when a stream needs processing, the analysis for one
  request. Each stops with the work
  that needed it.
- Synth and DSP each have **their own native program**, owned by an Erlang
  process the way `ba_audio_engine` owns the engine: it starts it as a port,
  configures it (MIDI driver, plug-in, parameters) and stops with it. A
  crashing synth or plug-in never stops playback.
- **Audio goes native to native**, never through Erlang. The engine gains one
  generic feature, not one per service: a local input of timestamped frames
  over loopback UDP (synth, and DSP results), and later a local output of
  decoded frames (DSP input). Erlang only connects the two ends.
- MIDI goes straight to the synth's native part; Erlang chooses the driver.
  OSC and MIDI fall under the capture right.
- On iOS, which cannot start programs, these would be threads in the app,
  as the engine is.
- UI idea: synth, DSP and the Monitor appear in the graph as companions
  near their Device, with the streams between them visible.

**Steps.**
1. *Done 2026-12-17.* The engine's local input (`start_capture` with source `local` answers
   with a loopback port); `ba_synth` and the native `ba_synth` program,
   which sends the same 440 Hz tone; published through `ba_audio_capture`
   when `broadcast_capture_source` is `synth`. Frames carry the machine's
   host clock; Session time comes with step 4.
2. *Done 2026-12-17.* Regression tests use the synth instead of `tone`, and
   the tone is removed from the three shells.
3. *Done 2026-12-17.* Synth commands over the port: text lines on stdin.
   `tones HZ:MS ...` plays a sequence once; `synth_tones` (owner-local Device
   API) sends a random 3 s one. Calibration signals come from our own
   generator, not SuperCollider: exact, deterministic and on every platform.
   `cli-synth-tones-integration.py` checks the sequence arrives intact.
4. A speaker and a microphone: play the sequence through a real speaker,
   record it with a microphone and analyse the recording against it
   (`tests/macOS/acoustic-tones.py`, run by hand: audible, needs microphone
   permission). *Passed 2026-12-17 on a MacBook:* all tones in order, lengths
   within 10 ms, levels -30 to -44 dBFS (the speaker, room and microphone's
   frequency response).
   *Scheduling done 2026-12-17:* `synth_tones` takes a Session time
   (`session_ns`, default 500 ms ahead). `ba_audio_capture` turns it into host
   time with one engine `clock` reading (the synth shares the engine's host
   clock, so it needs no clock map of its own); the synth goes silent and
   starts the sequence on the first frame at that time. A listener plays it
   one Response time later, measured within 0.05 ms by cross-correlating the
   recording with the synth's own samples. The acoustic test reports the
   arrival through the air.
   *Analysis done 2026-12-17:* measuring is the system's job, not the
   tests'. The native `ba_analysis` (native/analysis), owned by Erlang
   `ba_analysis` like the synth, runs once per request beside the engine and
   reads the recorder's WAV. The synth's samples come from one shared
   header (native/synth/signals.h), so the reference is the code that played.
   `analyse_tones` (owner-local Device API) replies the arrival and each
   tone's level and margin above the room. Each analysis is its own process
   under `ba_audio_sup`: `analyse_tones` replies an id at once and
   `analysis_result` waits, so a recording is analysed while the next one
   plays. Sequences are 4 s of 30-80 ms tones at 100-10000 Hz (about 70
   frequencies).
   *Output correction 2026-12-17:* the first acoustic run arrived 18 ms
   early: macOS's reported output plus input latency (device latency, safety
   offset, stream latency) is that much too large on a MacBook. One speaker
   and one microphone measure only their sum; charging it all to the speaker
   gives the right differences between speakers measured with the same
   microphone, which is what sync needs. `output_correction` (owner-local
   Device API, saved as `output_correction_ms`) is added to the time the
   shell says a frame reaches the speaker; every engine the Device starts
   gets it. One value per Device for now, though it belongs to the output
   device it was measured on. The acoustic test measures, sets it, and
   measures again (within 1 ms). Each round is 3 plays, corrected by their
   median; each play prints the Devices' counters.
   *Passed 2026-12-18 on a MacBook:* -21.01, -21.00, -21.30 ms before; a
   -21.01 ms correction; then +0.03, -0.30, -0.28 ms (spread 0.3 ms both
   rounds), no counter changes. An earlier run had two plays 4-6 ms late with
   a level 5 dB lower; not seen again, cause unknown (a reflection taken for
   the direct sound is one candidate).
   *Sweep 2026-12-18:* `synth_sweep` plays an exponential sine sweep (default
   20-20000 Hz, 4 s, 10 ms fades; native/synth/signals.h is now the shared
   signal code). `analyse_sweep` deconvolves the recording into the impulse
   response: the direct sound is the earliest peak within 10 dB of the
   strongest, at most 30 ms before it (so a stronger reflection is not taken
   for it), to a fraction of a frame; it also replies how much later the
   strongest peak is, the response's margin over its noise, and the gain by
   1/3 octave from the first 100 ms. Over the network alone the bands are
   flat to -0.7 dB at 16 kHz (the playback's resampling). The acoustic test
   uses the sweep by default (--tones for the tone sequences).
   *Passed 2026-12-18 on a MacBook:* -21.52, -21.55, -21.54 ms before
   (spread 0.03 ms, ten times tighter than the tones); a -21.54 ms
   correction; then +0.01, +0.16, +0.03 ms. The direct sound was the
   strongest peak in every play, 60-72 dB above the response's noise. The
   bands repeat within about 0.5 dB from 100 Hz up: falling below 250 Hz
   (-30 dB at 100 Hz), dips at 500-630 Hz and 2.5 kHz, strongest at 4 kHz
   (-7 dB), -21 dB at 16 kHz.
5. MIDI and OSC input. Music may later come from an embedded engine
   (Csound, Pure Data) or SuperCollider for Sonic Pi.
6. The DSP process: the engine's local output, then LV2 first (most Devices
   are likely Linux or Android).
7. The graph companions.

### Distributed DSP and automatic acoustic calibration

The [November plan](old-stuff/2026-12-07/PLAN.md) put calibration on the same
distributed processing platform intended for later DSP. The proposal is to
build the smallest useful part of that platform through calibration. Review
existing DSP libraries and the owner's calibration approach before choosing
an algorithm or plug-in interface.

- **Listening-position experiment, later.** With Calibration consent, schedule a known
  signal on two speakers in turn. Use one stationary microphone to estimate
  relative arrival time and level at the listening position. Repeat to see
  how much the result varies. This measures the whole acoustic path,
  including distance. It cannot isolate hardware latency by itself.
- **Correction.** Apply per-output timing and gain corrections, then measure
  again. Compare the residual timing and level differences with the original
  spread. Separate repeatable offsets from clock drift and jitter.
- **Distributed work.** Let a Device request analysis from a capable,
  consenting provider. Start with analysis near the microphone. Demonstrate
  the same task on another Device using a native media path and explicit
  permission for any audio sent off the recording Device. Erlang coordinates
  work and receives bounded results. Samples stay native.
- **Scalable processing.** Extend to continuous processing only after deciding
  how to express latency, capacity and what happens when a worker leaves.
  Support existing DSP plug-ins, multichannel routing and eventually rendering
  objects or channels over calibrated speakers. Format choice remains open.

Today's Automatic Response time adjusts the shared playback budget from
listener measurements. It does not listen to speakers. Calibration consent
alone does not run an acoustic measurement.

### Progressive spatial rendering — research idea, 2026-12-16

Imagine one sound object moving through a room of 100 automatically
calibrated speakers. Can the streams gradually diverge by destination
without sending every object to every speaker or making the source render
100 separate outputs? This is a research question. No format, algorithm
or implementation sequence has been chosen.

- **Describe the scene.** An application supplies audio objects and timed
  trajectories. Keep the logical processing graph independent of where its
  processors run. Allow existing plug-ins, processors written for BEAM Audio
  and conventional audio applications connected through standard interfaces.
- **Send requirements upstream.** Explore whether a branch can summarize
  its speakers' spatial coverage, frequency range, timing and available
  processing using the Watch and fold pattern. What must a parent know to
  serve the branch without tracking every speaker?
- **Specialize audio downstream.** A native processor at a branch could
  forward objects unchanged, omit irrelevant ones or mix shared contributions
  into regional channels. Preserve separate signals wherever later rendering
  still needs them. Apply final timing and gain corrections at each output.
  How early must a new region receive an approaching object for a smooth handoff?
- **Choose where to process.** Network neighbours, acoustic regions and
  processing assignments can differ. A workstation could render for distant
  speakers. How should the Session adapt when a processor or relay leaves
  while preserving presentation deadlines?

For a fixed linear renderer, examine the matrix mapping input signals to
each region's speaker outputs. Its rank gives the minimum number of independent
intermediate channels for an exact linear factorization at that branch.
Compare central, per-speaker and progressive rendering for the same scene.
Measure traffic per link, processing cost, latency and acoustic error. Include
moving objects and the cost of changing the mix. A single moving object can
demonstrate routing, but testing mix reduction needs multiple independent sources.

### Synchronized playback on the source Mac

**Implemented on macOS, tested by CLI only.** The
[Mac tap](../native/audio_engine/adapters/macOS/adapter.mm) uses
`CATapMutedWhenTapped` and excludes engine processes. With its speaker on,
an on-air Device opens a speaker for its own stream. Its Sender loops each
packet and report to `LocalConn`, so the stream plays from the normal receive
buffer at Session time (`cli-self-listen-integration.py`).

1. **Hardware check.** On 5 GHz, a Mac playing music on air: no early
   original, its own speaker in time with a remote one (compare with a
   calibration recording). Normal output returns on stop, permission loss,
   engine crash and leaving the Session. Mac and Mac Web on air together on
   one Mac: both taps mute the same original; check each plays once.
2. **Engine fixes from review: done 2026-12-21, compile-checked; run
   `cli-self-listen-integration.py` with the next build.** `report_due_` is
   atomic; `LocalConn` packets go to a packet-thread-only queue read after
   the senders drain in the same turn, and `Ice::push` is a lock-free ring
   again (libjuice's one poll thread is its only producer); test loss uses
   its own generator, not `std::rand()`. Not measured before and after.
3. **Windows and iPhone.** Process loopback and the broadcast extension
   cannot silence what they record. On an iPhone the original keeps playing,
   so playing its own broadcast too was heard as an echo (2026-12-21); an
   iPhone no longer plays its own broadcast. Windows: ChatGPT's virtual
   audio driver route.
4. The original physical observation, two on-air Devices broadcasting at
   −96 dB, is not explained yet. Check what each was meant to capture.

### OS audio driver and shared engine

Explore a virtual audio output that other apps can select. Decide which
parts of the native engine belong in the OS audio component and which
belong in a shared process owning hardware I/O and timing for multiple local
Devices. Compare this with the app-only capture path for latency, failure
recovery, installation, signing, updates and redistribution. Start with macOS.
The driver and shared process remain design options. Neither is installed
by the current Mac build.

Owner's goal, 2026-12-23: playback continues while the app itself is updated and
restarted. The engine would outlive the app and keep its streams; the new version
then takes control and may rebuild them. On desktop this needs the shared
process above. On phones the owner suggests a small helper app that hosts the
engine; whether iOS and Android allow it is not researched. Open questions: the
control protocol between two versions, how a new controller adopts running
streams, and how the clock and keys stay valid meanwhile.

## Long term — formalize the communication protocols

Before extracting a library, agree on two observable outcomes in the
[communication draft](COMMUNICATION.md#what-newest-means-today).

- What should two receivers return when the same author sends different
  values at the same revision in opposite orders?
- What should a caller receive when some replies arrive and a return path
  breaks? Specify the partial result and stopping reason.

Compare brute and optimized gossip for eligible records under the same
delivery assumptions. Test request completion separately. Keep repository extraction
and changes to authentication pending that review.

## Later — report a problem from the app (owner's idea, 2026-12-23)

A separate feature after the Phase 6 split. The user reports a bug or
suggests a feature in the UI. The app collects basic data from the Session
graph, existing diagnostics and crash reports. The user reviews it before
sending and may add contact details for a reply when a fix is available.
Open issues are visible to everyone, and users can create new ones.

Proposed: keep contact details, logs and crash files in private storage and
publish only a cleaned summary as an issue. Logs can contain Device IDs and
invitation links. No documented way to upload files to GitHub issues through
the REST API was found in a quick search, so the issue would refer to the
privately stored report. Confirm this before designing. Open: who runs the
receiving service, how long reports are kept, abuse limits, and whether users
without a GitHub account can create issues.

## Later — nonblocking work

- Revisit [playback loss during departures](PROGRESS.md#safe-departures-diagnostic--2026-12-14)
  when useful. Listener 9 added 438,528 missing frames. Correlate the first
  increase with route, clock, queue and Response time changes.
- Keep the [Erlang conventions](DESIGN.md#erlang-coding-conventions).
  Full Dialyzer coverage remains open. Profiling (step 7) stays deferred.
- **Review notes (Gemini, 2026-12-20), not started.** Worth doing when the
  modules are next touched: one shared speaker start/stop helper for
  `ba_audio_capture` and `ba_media_session`, which now both implement it;
  presentation and clock changes pushed to subscribers (`pg`) instead of the
  250 ms heartbeat poll, measured first. Lower value: `gen_statem` for
  `ba_audio_capture`, tagged monitors instead of the monitor maps, and a
  semaphore instead of a promise in `on_packet_thread` (control commands only).

### Network and transport

- Compare failed phone-to-ThinkPad ICE checks with the working Mac route.
  Collect Windows logs and CLI state, then compare school Wi-Fi and a
  hotspot when available. Check address and gateway changes during handover.
- Verify direct-first TURN fallback with a real relay and review port capacity.
  Audit ordinary control sends that still use Reception. The
  [join-only Reception proposal](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented)
  awaits review.
  An idea from the owner for its check-ins: **the Session takes turns.** Devices gossip who
  last checked in at Reception and when; when about two minutes have passed, one of them
  does it, instead of each Device at random times. Reception would then hold a few
  connections per Session and almost no state. A list of stored addresses alone is not
  enough (the proposal says why), so a newcomer still needs one member connected or
  waits for the next check-in. Open: two Devices checking in at once, and that wait.
- Use the next large-session profiling run to compare monitor traffic and CPU
  at 128 Devices before considering changes to cryptography.

### Platform and audio

- Validate locked-phone broadcast recovery, hardware interruptions, speaker
  timing and failure traces against audible glitches. Photos playback worked
  on the iPhone and Mac. Music silence during broadcast remains unexplained.
- Test the optional iOS extension engine host with app playback, broadcast
  transitions, backgrounding and return to app playback. Check memory use
  and controller recovery. The Xcode switch remains off by default.
- Check remote and mixed-version relay behaviour, Windows and Linux null
  output, iOS and Windows runtime recovery, and minimum OS compatibility.
- Measure packet waiting and 20 ms batching on phones, Linux and Windows.
  Measure battery use directly before claiming savings.

### Tooling and deferred decisions

- Remote microphone and speaker controls are deferred. The buttons are
  disabled placeholders. No remote open, close, mute or unmute requests
  are implemented, even with automatic approval enabled.
- Check the sender counter used by `audio-flowing`. Migrate remaining
  probe-based system checks to `beamaudio` as those checks are touched.
- Capture already anchors sample positions to Session time. Receivers
  apply the shared Response time. Moving the final presentation calculation
  to capture remains a design question. See [audio timing](DESIGN.md).
- Faster recovery and further battery work remain deferred.
- Keep live-only ban retention and saved privilege conversion separate from
  Kick and Leave. Broader module and dependency changes remain deferred.

## Extracting Swarm

Target [architecture](PROTOCOL-ARCHITECTURE.md) and [Erlang interface](SWARM.md).
Review one step at a time. This is a proposed sequence, not a migration in progress.
Keep BEAM Audio running through each step. Preserve invitation links, existing
Session IDs, rights, return behaviour, CLI contracts and native media paths.

1. **Specify and trace one request.** Follow an existing [read and reply](../src/session/gossip/ba_gossip_send.erl) over A–B–C. Document what happens if B leaves, the request expires or two replies arrive. Write down what the caller must know. Apply the same contract on paper to the 20-speaker case. Keep the existing wire format.
2. **Introduce the Swarm API and hide return routing.** Implement the smallest group values first, a peer and the whole swarm. Move one existing caller behind the contract without changing delivery. Today the first incoming hop is stored with a request. Keep that short-lived mechanism as the baseline. Compare it with a bidirectional stream to a known endpoint and, separately, a routed query implementation such as Zenoh. A direct stream still needs discovery and cannot by itself collect multiple replies. Measure state per outstanding request, bytes, expiry cleanup and success after link loss. Never retry a non-idempotent action blindly.
3. **Isolate connectivity and negotiate one role.** Move join, leave, discovery and link recovery behind a swarm handle. Keep tab management, audio consent and playback lifecycle in BEAM Audio. Separate link lifecycle from neighbour policy. Specify bootstrap, versions, refusal and older-peer behaviour with [CDDL](protocols/neighbour.cddl) and examples. Exercise an optional capability on one link before forwarding it. Compare Iroh with ExICE only at this boundary. Keep existing wire identity and rights.
4. **Improve neighbour and route selection.** Use bounded exploration and accumulated path measurements beyond one hop. Prefer stable improvements and independent backup paths. Preserve outside contacts for partition recovery. Use HyParView and Plumtree as references. Move generic signing, publication and repair behind Swarm while leaving audio topic meanings with BEAM Audio. Migrate one gossip operation and one stream provider search independently. Compare with current first-available selection under the same conditions.
5. **Prove group operations.** Add neighbour and protocol selectors, group algebra and immutable snapshots. Use explicit area assignments first. Run the silent cinema case with indirect members, a missing speaker, duplicated replies and a changing route. Support mixed versions explicitly. Only then extend calibration planning and execution.
6. **Add spatial selection and visualization.** Start with a local 2D floor plan, explicit speaker assignments and position uncertainty. Evaluate Voronoi cells for coverage previews and Delaunay edges for nearby candidates. Expose points, polygons and edges in the same coordinate frame to the UI. Draw measured connectivity and actual stream routes separately. Keep manual assignments authoritative. Geometry alone cannot determine acoustic coverage or link quality.
7. **Scale Reception when evidence warrants it.** First restore the correct mailbox after owner restart, distinguish lookup and setup failover, and bound lookup and presence work. Compare NATS for inter-worker signalling only when splitting a single busy swarm across workers. Keep direct peer traffic independent.
8. **Prove independent use.** Once the consumers use the public interface, isolate Swarm as an OTP application inside BEAM-Audio. Check that the dependencies point from BEAM Audio to Swarm and that the warehouse example can use discovery and request/reply without audio, AVOIN or an external broker. Preserve the two-repository build. Retire compatibility wrappers only after all callers have moved.

At every step, compare behaviour against the existing implementation. Keep the
wire unchanged until a separately reviewed protocol revision is necessary.
Library comparisons, spatial features and infrastructure work are independent
of packaging. They need not delay extraction. See the [evaluation criteria](PROTOCOL-ARCHITECTURE.md#how-to-decide-whether-to-reuse-a-library).
