# Current plan

Rewritten 2026-11-27. Completed work and validation limits are in
[PROGRESS.md](PROGRESS.md); the earlier plan, including the GStreamer-era
history and the 2026-11-21 on-device checklists, is in git history.

## Where we are (owner 2026-11-27)

- **Phase 1, connect all Devices: done.**
- **Phase 2, many-to-many audio: done.** Mac app, Mac web and iPhone stream to
  each other and sound good; the iPhone goes ON AIR through the system
  broadcast. The owner treats the 2026-11-21 checks (track requests, playback
  gossip, Automatic Response time, level meters, mix gain, Wi-Fi off/on) as
  covered by phase 2; remaining problems are listed under Known issues.
- **Windows audio: implemented 2026-11-27, owner test next.** Same engine,
  WASAPI shell. See PROGRESS.md for what was measured on the PC.

## Now

### Code cleanup review (owner requested 2026-12-07; planning only)

Review responsibilities and ownership before moving files. For every candidate,
record the intended design, actual behaviour and callers, why it was introduced
(history/tests), whether it is still needed, and the smallest proposed change.
Classify it as a defect, unfinished migration, obsolete implementation, deliberate
platform difference, or stale documentation. Do not infer dead code from missing
text references alone: OTP child specs, callbacks, dynamic dispatch, bridges,
packaged releases and native entry points also count as callers.

Review in this order, proposing one small implementation batch at a time:

1. **Agree on the design baseline and correct stale maps.** Compare workspace
   instructions, ARCHITECTURE, CODE_LAYOUT and actual build inputs. The workspace
   still describes `src/control`, `src/Audio` and `src/Services`; the documented
   2026-11-29 layout deliberately uses feature folders, `native/audio_engine`
   and `services/reception`. Flag this discrepancy before any directory moves.
   CODE_LAYOUT also still lists the removed `ba_monitor_stream`; src/README has
   old path links. Distinguish stale documentation from runtime violations.
2. **Find removable leftovers.** Trace superseded Monitor protocols, old saved-
   state/wire aliases, launch modes, migration hooks, fixtures and packaging
   files. Initial candidates: CLI's documented legacy invitation-file fallback,
   compatibility-only `--all` handling and the `ba_core` build cleanup hooks.
   These are candidates, not approved deletions; verify supported callers and
   preserved identities/state first. Delete obsolete implementation and its
   obsolete tests/docs together; keep tests proving current behaviour.
3. **Check lifecycle and state ownership.** Trace supervision, engine/port and
   ETS ownership, Session namespaces, pending calls, timers and shutdown paths.
   Start with ba_session_scope, ba_sessions, ba_session_device_sup and
   ba_audio_engine. Separate persistent identity/admission from live paths and
   per-request collections. Review broad exception catches for hidden failures.
   Prefer existing OTP lifecycle/request mechanisms where they fit; justify
   Session-specific machinery instead of replacing it wholesale.
4. **Reuse mechanisms with the same responsibility.** Compare Apple network
   watchers (iOS setup versus shared NetworkPathWatcher), local/Azure resource
   readers, test process/Reception setup, API/CLI/web validation and diagnostic
   projections. Consolidate only equivalent behaviour; preserve platform and
   deployment boundaries. Prefer small existing modules or pure helpers to a
   new generic framework. Network reset policy changes remain a separate fix.
5. **Verify the native/control boundary and standard protocols.** Trace engine
   commands and events to confirm audio payloads remain native. Review timing,
   loss/recovery, buffer and meter ownership against ARCHITECTURE. The native
   recovery implementation uses a custom BANK NACK message; assess its purpose
   and standards gap, but treat protocol/backend replacement as architecture
   work rather than incidental cleanup. Keep control/signalling in the BEAM.
6. **Simplify module boundaries, then consider hierarchy.** Review mixed
   responsibilities in ba_cli_monitor, ba_gossip, ba_device_api and the native
   engine coordinator. Size is a clue, not grounds for splitting. Group by
   responsibility and failure owner, keep one public command path, and extract
   only independently meaningful modules. Avoid global renames and unnecessary
   OTP applications; preserve runtime/protocol/identity names during moves.
7. **Check core/product separation and build/test clarity.** Distinguish
   integration-runner use of OpenSound from actual core build dependencies.
   Check product strings in reusable platform bridges, source versus generated
   artifacts, release manifests and tests that reach into internal state.
   Prefer CLI/API integration tests and shared fixtures; preserve focused unit
   tests for ownership/state transitions and fix obsolete assertions separately.

Deliver a prioritized finding list with file references, evidence, historical
reason (or explicitly unknown), proposed action (keep/remove/reuse/move), risk
and the minimum relevant validation. Begin implementation only after the owner
chooses the first batch. Use focused checks per batch; no full regression,
build, deployment, commit or broad reorganization during this planning review.

Local complex-test resource sampling (2026-12-07): one shared background
sampler now covers repository-runner suites and direct Session load/regress-
test runs, without nested duplicates. Local CPU uses interval counter deltas;
Mac memory has explicit VM categories/pressure, process totals are labelled
summed RSS. Twelve focused tests and a live two-sample macOS check passed;
Linux/Windows paths remain untested on their respective platforms.
Console output is now one compact line per sample, with units/caveats stated
once; complete diagnostic details stay in resource/suite logs. Thirteen
focused resource/runner checks pass after the output change.

Lab VM background resource sampling (2026-12-07): implemented as an independent
systemd service, with one-second timestamped CPU/memory journal output and up
to 60 recent samples in `bazure --status` (average/peak included). Requires a
new lab release and VM setup/update; not built or deployed. Existing multi-
Device VMs require recreation because the updater only covers one-Device VMs.

Azure Device-count operations now finish with the Device list, then status,
including CPU busy percentage, load averages and CPU count. Focused local
checks cover ordering, failure handling and the probe protocol; no Azure
placement or live status request was run for this change.

iPhone repeated drops (2026-12-07 01:33 Helsinki): new network diagnostics show
resets with identical recorded old/new path properties, both using Wi-Fi en0.
Next narrow the host's network-change trigger to connectivity-relevant changes;
check routes/addresses as well as interface type before suppressing updates.
The diagnostic change itself did not alter the broad NWPath comparison.

Session graph/Monitor refreshes now use bounded fresh collections, replacing
the retained `monitor_report` subscription. UI: five-second collection every
ten seconds while open; CLI: up to five seconds collecting plus a five-second
pause by default. Previous collections cannot supply Device rows or reports.
Rebuild/restart the collector runtime and Web assets to use this; older peers
may still emit the removed subscription protocol until rebuilt.

Azure placement now accepts `--devices N --max-per-vm M`, retaining memory
admission limits and explicit per-VM assignments for shrinking/zero. Existing
VMs still over the requested cap are rejected without placement changes;
automatic saved-identity migration is not implemented. Run with the cap after
reducing the current lab to fit; no Azure changes were executed here.

Neighbour recovery (2026-12-07): reconnecting control paths now release their
working-neighbour slots immediately, restore them only after ICE connects,
and expire stalled reconnections after 12 seconds. Existing ICE keepalives
handle silent connected peers; identity/history/privileges stay intact.
Build participating runtimes before checking this on iPhone/Azure.

Azure playback investigation (2026-12-07): all 50 Sweden Devices are on one
2-vCPU VM, which is CPU-saturated (load about 130, 144–168 runnable threads).
Memory-only placement admitted this load. Next establish a smaller working
baseline and CPU-aware capacity before treating the missing streams as a
consent issue. No Devices stopped, moved or resized during investigation.

Apple network-change diagnostics now carry old/new path details into
`runtime.log`; rebuild/install the iPhone app and inspect the next incident.
Reconnection policy is unchanged. Check whether resets coincide with a real
Wi-Fi/cellular/status change or updates without visible property changes.

CLI graph downloads now honor `--wait` without `--until`: collect for the full
duration and return available reports (default 10 s). Compiled and focused
checks passed; a running local Monitor must restart to load the updated handler.

Live iPhone neighbour investigation (2026-12-07): address repeated host
`network_changed` notifications before adding neighbour eviction. The phone's
log records 79 resets from 00:02 to 00:23; fresh graphs show it losing peers.
Check which NWPath changes trigger resets. The accepted-path timeout exemption
and reserved slots during reconnection are now fixed; on-device validation
remains. Findings and collection limits are in PROGRESS.

Investigated the 2026-12-06 full test run (PROGRESS, 2026-12-07). Next:
repair standalone-engine publication ownership and early CLI timeout validation;
update obsolete test fixtures; isolate Session restoration and Monitor departure
failures before treating them as stale assertions. No implementation fixes yet.

Add further collected audio measurements (dropouts, stop delay) to graph
nodes' `audio_measurements`, next to speaker startup. Keep current state and
measurement history apart.

**Diagnostics as `beamaudio` features (owner 2026-12-06).** The Session load
regression is now a list of `beamaudio` commands (PROGRESS, "Test Devices
through the CLI"); it passed at 16 Devices and is not yet run at 100 or 1000.
Moving to it dropped diagnostics that the old Python driver dug out itself:
frame traces, the standby-change trace, worker-pause checks, the packet-loss
mode, per-VM Erlang statistics and Monitor block accounting. They come back
as CLI functionality that tests use and engineers use on their own Sessions,
not as test code. In order:

1. **Explain failures in `monitor --output graph --until`.** For a Device that
   fails a check or is missing from the graph, read it directly on this
   machine (startup result, neighbour search state, last errors), so a gossip
   failure shows its cause and not only "no report from device-7".
2. **Per-VM statistics in the graph:** Erlang process count, VM memory and run
   queue as a published field of each Device's report.
3. **Packet loss:** a `--loss` option and a `playing` condition that requires
   recovered packets.
4. **Paused workers:** published state stays readable while its owner is
   paused; a small Erlang test, since it is a property of one Device.
5. **Frame traces** only when a real problem needs them; the graph already
   carries speaker startup, late and missing frames, jumps and longest run.

The graph collect ends when every named neighbour has reported, after 2 s idle
or 10 s at most; check at 1000 Devices whether that, and 32 blocks a report,
are enough. Measure the impact of the per-second native snapshot on the packet
thread under load.

Graph nodes show available published peak levels; manually verify the graph on
the target apps, including compact cards, stale readings and Devices with no
meter permission.

One-shot Monitor graph reports now compress before gossip and wait through the
existing collection deadline, or until every Device named as a neighbour has reported. The 128-Device run improved from 7 to 102 reports
but remained incomplete; investigate the 26 missing blocks and host load. Older
Devices cannot decode compressed one-shot reports, so rebuild peers together.

Playback response reports now coalesce stable measurements and level-interest
requests can suppress concurrent duplicates. The first 128-Device comparison
reduced level-interest gossip but still failed Monitor, native responsiveness
and audio checks; investigate the remaining collection and load bottlenecks.

The 128-Device run exposed synchronous stream-description and route-update
timeouts under load. Provider description requests are now asynchronous and
coalesced; verify in a future load run, then investigate the still-blocking
route updates and native engine responsiveness. The run also recorded late
packets and missing playback frames; separate startup from steady-state timing.
See PROGRESS for the first 128-Device results. Next isolate native command
stalls and gossip collection before changing deadlines.

`./scripts/regress-test 100 120` runs the regression at 100 Devices with
audio, 120 s a step; a passing run at that size is still pending.
The 16-Device audio regression now passes after preserving ICE gathering state
in stream signalling. Rebuild all participating Devices before testing this
protocol change; rerun the 200-Device scenario separately when requested.

Graph zoom now scales positions while keeping strokes, markers and labels at
fixed screen sizes. Check this visually after rebuilding.

The shared UI graph now uses a cached force-directed mesh, without pinning this
Device at the centre, with canvas drag/pinch/wheel navigation and Fit controls.
Inspect the layout and gestures on iPhone after rebuilding; only focused checks
have run, without an on-device audio/performance measurement.

Continuous monitoring and expanded UI graphs now follow initial reports and
state changes. Idle refreshes read local copies. Build participating Devices
before checking the new protocol on iPhone/Azure; explicit one-shot collection
remains available for fresh diagnostic assertions. No deployment is included.

The Device UI lists the Session owner's accepted neighbours, excluding discovery
paths and connection history. Verify on iPhone after rebuilding. Repeated network
change notifications and the resulting path restarts remain under investigation.

The 100-Device audio setup now signals ICE candidates before STUN completes:
one rerun delivered and rendered tone on all 99 listeners. That run exposed
Monitor graph reads timing out on busy media workers; topology now uses their
published connection state instead. Focused tests pass. The final rerun received
100/100 graph reports but audio could not open: native stack samples locate the
stall in macOS Core Audio device initialization. Retest the full scenario when
host output initialization works; a complete passing run is still outstanding.
Zero packet loss and every-packet deadlines are not regression assertions yet.

The [published Device state plan](#published-device-state-and-change-notifications)
now covers ordinary audio status reads and asynchronous audio controls.
Use the existing graph regression as later steps reach membership and gossip.

The CLI can start an audio-disabled Device and ask for responding Session
Devices using a bounded Quiescence request. Update participating builds and
check it on a live, connected Session; unreachable and older Devices cannot be
counted. The join search retains its existing deadline and attempt pacing.


**Azure Session lab.** The [lab](../tests/lab/README.md) creates N new Linux
Device VMs (`azure-lab.py --devices N`) from the published Linux release, and
`--tear` deletes it. They join the owner's Session from its invitation, and
the deployment succeeds only when every one sees all the others. SSH is
restricted to the controller's public /32; Device UDP is allowed from and to
any Internet IP, as well as within the private subnet.
Check `azure-lab.py --status` on an existing Azure lab using the owner's Azure
CLI session. Device placement and Web UI uploads still use SSH.
When live testing resumes, verify that the Sweden and local graphs recover
after a Reception restart with the registration check enabled.
The earlier two-host build-and-test mode is retired; cross-host direct UDP and
bidirectional chat had passed there. Next, run `--devices` on Azure for the
first time, then test loss of Reception after bootstrap without stopping the
shared production service. Keep audio and Internet/NAT tests separate.

### Audio forwarding through neighbours

Erlang stream routing is under `src/network/stream_routing/` and neighbour
discovery and maintenance are under `src/network/neighbours/`.

Start with one unchanged ON AIR stream and a four-Device diamond. A is the
source, B and C receive from A, and D can receive from B and C. D keeps its
original subscription and the source's sample timeline as the incoming route
changes. Leave the ON AIR publication and its metadata in place.

1. **Report duplicate arrivals (implemented).** The native engine sends
   bounded metadata batches to Erlang. It records the stream, incoming
   connection, packet sequence and sample timestamp, arrival time, and
   rejection reason. For a confirmed copy,
   include the first accepted connection and arrival time. SRTP's replay
   result alone does not confirm either the first connection or that the
   delayed packet was authentic. Keep encoding and control I/O off the
   packet thread and count overflow.
2. **Select and hold in Erlang (implemented with synthetic inputs).** Compare
   a short sample of the same stream on the available connections. Keep a
   confirmed, timely input and report duplicate packets to other inputs that
   add no useful packets. The provider decides locally whether to pause. One
   Erlang process serializes these decisions per publication incarnation so
   that a mixed sequence of first arrivals cannot put every input on hold.
   A pause keeps the link and the standby subscription. On failure, report to a
   standby that audio is needed. Periodic reevaluation measures a candidate
   alongside the current input before putting either on hold. Connect
   multiple real inputs in step 3.
3. **Forward in the native engine.** Add a route for unchanged encoded media
   from an input to an authorized neighbour, including the source's timing
   mapping. Each Device forwards an original packet at most once to each
   active downstream neighbour. Mark it seen before forwarding and discard
   duplicates and packets older than the receive window. Hold and resume
   toggle only that neighbour's output for this stream. A forwarder offers
   capacity within its local sending budget. Check that D sees both copies,
   holds one and resumes it when the active branch is removed.
   Native forwarding now carries authenticated original packets and sender
   reports on explicitly configured outputs. Clock probes reach the source
   through the forwarders, and downstream NACKs can use their packet history.
   An active receiver can provide its stream to an explicitly contracted
   listener, with up to 16 downstream workers and per-listener flow control.
   Connected workers now register their input for the SSRC, and matching
   workers can share the native receiver. A four-engine local test configures
   routes directly and checks the emitted hold and resume decisions. Still
   needed: open multiple upstream media workers from one ordinary subscription
   and test the diamond end to end through the Session control path.
4. **Discover and subscribe through neighbours.** On ON AIR, a listener asks
   its neighbours about that publication. A neighbour can offer available
   capacity immediately, but confirms a feed only when it is the source or
   is receiving fresh audio. Share pending searches per publication, and
   forward each search ID at most once per Device with bounded fan-out and
   depth. Let the first usable feeds and the hold policy select branches
   without a separate topology algorithm in the first experiment. Verify
   discovery in the diamond without preconfiguring D's upstream. Also cut
   access to A and check that waiting neighbours cannot keep reporting a
   usable feed to each other.
   A contracted listener's endpoint can now wait locally for its source,
   retrying until the source appears or the listener withdraws. Audio
   automation also establishes forwarding contracts for eligible contacts.
   Listeners now search neighbours (`seek:` / `feed:`) with bounded fan-out
   and depth, share pending searches per publication, forward each search ID at
   most once, and open media paths only to neighbours that confirm they are the
   source or are receiving fresh authenticated audio (`ba_media_session`
   `audio_fresh`). Live Session diamond and cut-access checks remain to be run.

   The 16-Device Session regression now goes on air, records playback and
   gossip, and maps the live neighbour and media connections. The 30-second
   loopback run passed with ten listeners receiving exclusively through
   mirrors. Check rejoin and branch recovery across hosts.
   The upstream policy now keeps one sending provider and at most one held
   standby per publication. Measure the audible interruption when the
   sending path is lost on a live network.

   Connection graphs are assembled by `src/network/maps/ba_connection_map.erl`.
   The local Device API exposes `connection_graph` for the UI. A wider UI view
   can merge snapshots collected from other Devices when that view is added.
5. **Recovery over spare inputs (owner idea 2026-12-06; not started).** Now a
   lost packet is asked for once per open input: the source first, then the
   held standby 30 ms later (the regression's packet-loss mode exercised it;
   it returns as a `beamaudio` option, see Now).
   The idea:
   keep three inputs open, one sending and two held spares. A re-request
   never goes to the main input; it goes to both spares at once, one round,
   no further retries. Measure each spare's answer delay, then keep the main
   or switch to a spare that is better. In the background, now and then
   silently replace a spare with another neighbour, so every neighbour's
   latency is measured over time and reported in the graph. A Device-level
   handler reads those reports, drops slow neighbours and looks for better
   ones. Points to settle first:
   - A spare answers from its history, so its resend delay is a round trip to
     it, not how early its live stream would arrive (a mirror adds its own
     upstream). Choose the main by live arrival: briefly resume a spare and
     compare first copies, as the feed's duplicate comparison already does.
   - Without loss there are no resends to time. Clock probes (every 250 ms,
     now only to the source) could go to every input to give each one a
     steady round-trip reading.
   - Small Sessions may have no spare; then ask the main once.
   - A packet lost before the paths split (the publisher's uplink) may be
     missing on a mirror spare too; only the publisher's history has it.
     Count which input answered to see whether skipping the main loses
     packets.
   - Three inputs per listener: update the "up to two upstream providers"
     rule (`SESSION_STREAMS.md`, `OPERATION_TIMING.md`).
   Suggested order: (a) ask both spares at once (the main only without a
   spare), with per-input answers and delays in the graph; (b) clock probes
   to every input; (c) choose the main by live arrival, with spare rotation;
   (d) the Device-level neighbour handler.

### Device startup

`beamaudio` is the shared Device entry point. The launcher supplies the local
identity and state directory. The Device's OTP tree loads its settings,
restores saved participation and establishes fresh links asynchronously.
The CLI applies explicit options after the Device starts. A monitor starts or
attaches to an ordinary Device with audio disabled and lets it restore first.

A Session's Device Handler acts within that Session. Tests can use the normal
startup with isolated persistent state or `beamaudio:start_clean/1` with a
fresh directory and identity. Integration tests use separate VMs. Running
several Devices in one BEAM VM additionally requires Device-scoped names,
tables, identities and state directories.

### Direct transport

Devices carry Session traffic directly. Use the OS-preferred path first and
another available interface when needed. Reception helps discover contacts
and exchange fresh ICE details for direct links at join or repair. Gossip
uses the local neighbour graph. Native media connections follow subscriptions
to on-air sources. Media distribution through other Devices is a later design.

The school Wi-Fi test did not establish a Windows ↔ iPhone link. The TURN
experiment added optional coturn beside Reception after that test. If ICE
selects a TURN path, coturn forwards every datagram on it, including gossip
or audio. The planned relay deployment is superseded by direct transport.
The existing implementation gaps are the optional TURN configuration and the
Reception fallback for addressed messages such as stream setup and private
reads. Ordinary river forwarding never uses the Reception WebSocket. Keep
Reception delivery limited to ICE setup when removing those fallbacks.

### Forget, Ban and the Devices list (owner, 2026-12-02; built 2026-12-02)

- **Devices list:** the other Devices this Device has met during this run of
  the Session, from runtime memory only. This Device is not a row; its own
  privileges stay in the Session view.
- **Forget** (Device menu): local only, no privilege and no record. Close the
  direct path and drop the Device from this run's memory (`ba_gossip`
  already forgets a neighbour's records when its path closes). Neighbour repair
  then shows resilience: a live Device in a small Session returns soon; a
  stopped one, or one in a large Session, stays gone.
- **Kick and Kick everyone are removed** (with `ba_session:revoke/1`,
  `ba_join:kick_everyone/0`, the `remove_device` and `kick_everyone` commands
  and the `kick` and `kick_everyone` records). Rejoining takes one tap, so a
  kick changed little; Take off air handles unwanted sound and Leave remains.
- **The `kick_everyone` privilege becomes `ban`** (UI: Can ban), requested
  and answered like the others; a creating Device starts with `grant`,
  `on_air` and `ban`. This deliberately changes the signed privilege names:
  older Devices do not recognise `privilege:ban`. A Device's own saved
  `kick_everyone` loads as `ban` (`ba_privileges:saved/1`). Update Session, Device and UI vocabulary
  (OpenSound AGENTS.md, DESIGN_STANDARDS, TERMINOLOGY) to match.
- **Ban** is against the permanent Device ID, which changes only when an
  identity is deliberately made anew. A signed `ban` record about the Device,
  made by a Device holding `ban`, lasts for the Session; its author keeps it
  with its saved own records (topic `remember`), and others learn it from
  gossip and the greeting to a new neighbour. A later record can lift it (Unban).
  The banned Device leaves the Session. Since nobody approves joining (the
  join certificate is self-signed with the invitation key), every Device
  enforces the ban itself: it rejects the banned ID's records, requests and
  path setup, and does not list it. The aim is that the banned Device cannot
  come straight back; it need not be perfect. A Session with a persistent
  problem moves to a new link.
- Open: a banned Device that rejoins may find nobody who listens and stay
  alone in the Session without learning it is banned. A record to it
  would let it say so; nothing needs that yet.

**Gossip follow-ups (2026-12-01).** Requests are river records and new paths
are greeted ([ARCHITECTURE](ARCHITECTURE.md#session-gossip-the-river)). Open:
direct paths to a restarted Device can take over 30 s to reconnect, and
records it makes meanwhile wait for its first path (`session-privileges`
line 141 failed about one run in three before startup discovery changed).
Recheck reconnect time on real networks. A greeting sends live river records
and this Device's own neighbour records, one datagram each. Measure that burst
at 100 and 1000 Devices.

See [Startup neighbour discovery](#startup-neighbour-discovery) for the
implementation plan.

1. **Owner test: Windows ↔ iPhone.** Rebuild OpenSound on Windows (`./build.sh`)
   and the iPhone app (the shared engine changed: discontinuity rule, packet
   thread wake). Check: Windows plays the iPhone's broadcast; Windows ON AIR
   (system audio) plays on the iPhone and is not echoed back; Windows
   microphone; speaker off/on; Wi-Fi reconnect on the PC. Report audible
   problems and keep `builds/live/chat.log` if the engine crashes.
2. **Page zoom.** The owner confirmed it works in the apps.

3. **Nothing waits (owner 2026-11-29; AGENTS.md).** Done: both bridges
   answer each request in its own process; `ba_reception_connection` resolves the Reception host in a
   separate process; `ba_reception` keeps each Reception connection's
   state from `ba_reception_connection`'s events and sends as casts; closing a Session
   stops its workers outside `ba_sessions`. The calls still made inside
   callbacks (receiver to membership, membership to gossip and receptions)
   reach processes that answer from
   their own state, so none waits on the network. What a page shows is
   pushed when it changes (`ba_view_stream`, one loop for DeviceWeb and both
   bridges); the page no longer polls, and the iPhone pauses it in the
   background. Chat goes to the page as additions (2026-11-30), not as the
   whole history in each changed view. Check by hand: Wi-Fi off during audio and chat on the
   iPhone; the UI answers throughout, commands show pending state.

4. **Waiting for one manual pass (owner checks in the apps when convenient;
   automated tests pass for all of these).** Rebuild the Mac and iPhone apps,
   then: audio both ways with stream setup sent directly between the two
   Devices; chat history on a late joiner and a quick chat page during a
   network loss; typing in chat with Wi-Fi off (the engine no longer holds
   up the windows); the speaker off by itself when nobody is on air, on when
   someone is, and Ask after a button press; Wi-Fi off and back with relays
   through a neighbour; the Mac app switching networks (Wi-Fi off/on,
   Ethernet) reconnects at once; audio through a network switch (the old
   media connection plays until the new one connects, and the engine no
   longer stalls 5 s on the switch); ON AIR pressed many
   times. Windows when its build is settled.

## Published Device state and change notifications

The Device API is the interface for the UI, CLI and Monitor. The processes
that own audio, membership and other Device state publish their observations.
Other processes use the same read and notification contract. A caller reads the
last published value immediately, including its age where relevant. It can
ask for a refresh and receive a later update if the value changes. The first
read returns unknown when the owner has yet to publish.

1. **Shared read and notification contract (implemented for audio).** Use protected,
   Session-scoped ETS for published state and the existing view stream for
   delivery to the UI. Keep a single writer per property. Attach a revision
   and observation time to each publication. Make subscribing and reading the
   initial value safe against a concurrent update by registering interest
   before reading and comparing revisions. A refreshed timestamp alone
   updates freshness without notifying subscribers of a value change.
2. **Reuse the existing audio level sampler (implemented).** Extend the pattern in
   `ba_audio_observer` to audio worker status. A read with refresh returns
   the cached value and asks the owner to refresh asynchronously. Concurrent
   readers share one pending refresh per property. On timeout, clear the
   pending refresh and keep the last value with its age. Ignore a late reply
   from a superseded request or previous worker. Invalidate published state
   when its Session ends or its owner is replaced. Ordinary UI reads and
   command replies should use published audio state without calling each
   media worker. Keep detailed diagnostic reads on their explicit path.
3. **Separate audio command acceptance from completion (implemented for the
   three main audio controls).** Return the request
   ID and acceptance once local validation and enqueueing succeed. Publish
   the requested state and the last confirmed state separately. The owner
   reports completion, failure or supersession under that request ID. For
   example, ON AIR can show starting until the native engine confirms it.
   Keep permission and hardware transitions under their existing owners.
4. **Apply the contract to membership and gossip (16-Device validation complete).** Publish membership and
   path status as join, ICE and leave progress through their existing
   processes. Keep other Device reads responsive through those transitions.
   Track graph collection and peer reads as requests with deadlines. Keep
   signed gossip on the existing wire protocol. Measure queue delay
   separately from handler time, then move waits or split queues where the
   measurements show unrelated work is held up. Preserve revision ordering
   and delivery rules for control messages. The 16-Device loopback check
   did not reproduce the longer gossip queue delays. Use the same timing
   trace at 100 Devices before deciding whether to split gossip work.
5. **Validate each step.** Unit tests cover an unknown first value, two
   readers sharing a refresh, a changed reply, an unchanged reply, timeout
   and a stale reply after restart. Hold an engine reply open in a focused
   integration test and verify that UI status, chat and an unrelated control
   respond before releasing it. Confirm the affected control remains pending
   and then reports its real outcome. Run Regression 16 when the changes reach
   membership and gossip to check join, graph coverage and on-air playback.

The app now receives its initial view through the event stream. Published
changes wake the affected Session; only gossip age thresholds need a timed
refresh. Command replies remain available for standalone callers. The shared
frontend updates affected sections and postpones hidden panels until shown.

The remaining waits to trace are permission changes that require confirmed
revocation, media worker startup and route programming, and native audio
activation. Keep confirmation and ordering for each resource. Validate on
iPhone while a command is pending and while a large Session is joining.

## Startup neighbour discovery

Implemented for joining and reopening a Session. The configurable discovery
target defaults to four, with separate capacity for later inbound neighbours.
One working neighbour is enough to start exchanging Session records.

1. **Get a bounded contact list.** Reception samples up to eight mailbox
   advertisements. A Device tries one contact at a time and uses the rest
   as spares. A new search takes a fresh sample. Reception can advertise a
   Device before it has any neighbours, so a new Session can bootstrap.
2. **Spread one signed search.** The searching Device owns one search ID.
   The first working contact starts forwarding the signed request. Each
   forwarding Device chooses up to two eligible gossip paths, for at most
   three hops and 250 ms from signing. A Device can offer a callback once
   per search and still forward the request. The seed can also become a
   neighbour through its existing temporary path.
3. **Address callbacks to the searching Device.** Use the signed author
   ID and the existing Session mailbox for the ICE candidates and
   credentials. Send over a direct path when one is already up, otherwise
   send the setup message through Reception. The relays that forwarded the
   search keep no return route. The searching Device accepts callbacks
   for its current search and counts a neighbour once both sides accept
   and the direct path is up.
4. **Fill vacancies with the same procedure.** One accepted neighbour is
   enough to exchange Session gossip. The search stops when the Device
   reaches its target or the 20-second search deadline passes. A contact
   gets two seconds for setup or further progress before the next spare
   is tried. Late callbacks are ignored when the search ends. Losing a
   neighbour below target starts another search. A search that ends below
   target retries after five seconds, doubling to at most 60 seconds,
   and accepting a neighbour resets the delay.
5. **Replace the old startup selection when the new path works.** Remove the
   dependence on Session-wide `device` records for choosing startup
   neighbours and retire the startup lookup loop that the new procedure
   replaces. Keep link setup in `ba_direct_path`, forwarding in `ba_gossip`
   and the startup decision with the joining Device. Scope changes to those
   responsibilities so other consumers of Device records can be reviewed
   separately.

Use the existing Session integration harness to check a first join through
an introducer, a restart with fresh connection details, and an unreachable
first contact followed by a working one. Check that one link is usable in a
two-Device Session, that zero links resolves at the deadline, and that late
or duplicate callbacks cannot exceed the target.

## Playback clock (owner approved 2026-12-01: measure first)

**Why.** In a live Session on 2026-12-01 the Mac's Wi-Fi took 120–1000 ms to
reach its own router. Its best time-server round trip was about 490 ms
(iPhone: 46 ms), it stepped its clock nine times, and the measured Response
time need climbed from 341 to 637 ms within a minute. Automatic Response time
chased that clock error; a fixed 2 s played. When each Device reads UTC for
itself, one Device's poor path enters every measurement made against it. One
public server also receives four queries a minute from every Device.

**What has to agree.** Devices that hear each other need close agreement:
0.1 ms is 3.4 cm of sound path. Devices in different places need
milliseconds; the Response time absorbs their network delay. Absolute UTC
accuracy does not affect what anyone hears.

**The limit.** Only a round trip can be measured. Offset =
((t2 − t1) + (t3 − t4)) / 2 assumes both directions take equally long; the
difference between them is unobservable. Repeating an exchange removes
queueing delay (keep the lowest-delay samples) but not a consistent
difference such as Wi-Fi uplink against downlink. Exchanges over different
paths have independent differences, so combining several neighbours reduces
the error further.

**Proposal.**
1. **Master: an ON AIR Device's audio line.** Playback follows where the
   audio starts. Among ON AIR Devices one is chosen by a fixed rule known to
   every Device (for example longest on air, then lowest Device ID), as in
   PTP's best-master choice. A master change is slewed like drift, never a
   step. With nobody on air no playback clock is needed.
2. **Tiers along neighbours, without global knowledge.** Each Device tells
   its neighbours only (`neighbour` delivery, never the river) which master
   it follows, how many hops away it is and its estimated error (NTP's root
   distance: accumulated half round trips plus dispersion). Each Device
   follows the neighbour or neighbours with the best quality, so the
   master's neighbours form the first tier, theirs the second, and so on.
   Depth grows with the logarithm of the Session size.
3. **Two-way exchanges with timestamps taken natively at the socket**
   (kernel receive timestamps where available). Erlang scheduling and
   garbage collection add tens to hundreds of microseconds, which already
   exceeds the target. Keep the lowest-delay samples, fit offset and rate by
   regression over minutes (as chrony does) and combine two to four
   neighbours weighted by quality. Rate matters more than offset for audio;
   the player already corrects by rate.
4. **Carry it on media where a stream exists.** RTCP sender reports already
   map the sender's stream position to its line every 250 ms. RTCP XR
   (RFC 3611) receiver reference time and DLRR blocks complete the two-way
   exchange on the same connection. A Device that forwards a stream in a
   relay tree re-times it, as a PTP boundary clock does, so the media tree
   and the clock tree coincide. Neighbours without a stream between them
   exchange over their direct path. Erlang chooses whom to follow and
   publishes the policy; the native engine measures and applies.
5. **Prefer nearby neighbours.** Choose neighbours by low round trip at
   startup and in maintenance, so Devices in one room sit close in the tree,
   share its upstream error and differ only by their last hops (gradient
   clock synchronization).
6. **UTC stays a coarse anchor** for display, remote listeners and a first
   position. Read it rarely from a pool of large anycast services, with
   NTP's filtering: several samples, the lowest delay wins, and never a step
   on a sample slower than recent ones. Response time measurement uses the
   playback clock, not each Device's UTC.
7. **Microphone calibration remains the last step** for audible
   sub-millisecond alignment, because operating systems report output
   latency only approximately ([Next 3](#next)).

**Expected accuracy between neighbours after filtering (literature figures,
not measured here):** wired LAN with kernel timestamps 10–50 µs; good Wi-Fi
0.1–0.5 ms, worse under power saving; Internet 1–10 ms. Each tier adds about
its own link's error. 0.01 ms is beyond software timestamps on Wi-Fi.

**Roadmap and status (2026-12-01).** Nothing beyond 1 and 2 is built: there
is no master, no master rule, no tiers and no handling of a master leaving.
1. **Measure (built, not yet run between Devices).** Each speaker probes its
   stream's sender four times a second on the media connection and reports
   round trips, offset, drift and spread as `transport.timing.*`. Owner test:
   the Mac and the iPhone on good and congested Wi-Fi.
2. **Apply per stream (built 2026-12-01, owner request: test directly).**
   Every stream is still direct from its sender, so a listener needs no
   master: it moves its sender's report times onto its own clock by the
   measured offset: the first estimate at once, then at most 1 ms/s, but an
   estimate more than 20 ms away for four probes in a row applies at once as
   one re-position, as any timing error over 20 ms does. The
   estimate trusts only probes within the fastest round trip plus
   max(1 ms, half of it) over the last minute, and fits offset and rate
   across them when at least eight span 5 s (NTP's clock filter, chrony's
   regression); otherwise their median. Playback and the
   measured Response time need no longer include either Device's UTC error.
   A stream may re-position once, about a second after it starts.
3. **Master rule and tiers** (points 1–2 above), when streams are relayed or
   several ON AIR Devices need one timeline. That step answers who is master,
   when it is chosen and what happens when it goes offline.
The UTC filtering in 6 can be done independently.

**Replaces (approved 2026-12-01; each text changes when its part lands):**
the Decision in force "Each Device reads UTC itself; Session time is UTC";
"no … master clock" in Next 6; the side note of 2026-11-28 under Next 3 that
the UTC clock is accurate enough (calibration stays); and the Backlog line
"Clock master on an ON AIR Device".

**Open questions.** The master rule's details and behaviour when the master
leaves; several ON AIR Devices far apart (one master for every mix, or one
per stream); where measurement runs for Devices that only listen.

## Next

0. **Finish PLAN 6 first (owner, 2026-11-29).** It belongs to the refactor:
   one messaging path, then the standard registry. Fast recovery (1) then
   builds its stream re-setup on gossip instead of the link protocol it would
   replace. Partial view stays with Scale (5).
1. **Fast recovery from any network change (immediate goal, build next after
   the owner's full-system test).** Today audio returns about 15 s after the
   iPhone leaves Wi-Fi (PROGRESS 2026-11-21); the replacement-attempt fix since
   then is not re-measured. *Owner, 2026-11-29:* any network change, not only
   Wi-Fi ↔ mobile data; react to all of them as automatically and quickly as
   possible. Do not ask which kind of network it is: follow the path itself,
   since any relevant change along the way (a new local address, a changed
   NAT mapping, a path that stops answering) may need a visit to Reception.
   Design, make-before-break, using what the engine already has:
   - *Detect at once.* OS path notifications on every platform (iOS/macOS
     `NWPathMonitor`, Windows `NotifyIpInterfaceChange`) instead of the 2 s
     address poll. Built: iPhone, and the Mac app since 2026-11-30
     (`NetworkPathWatcher` in OpenSoundKit); each sends `network_changed`, and
     OTP replaces its Reception connections at once. Windows since 2026-12-02
     (`ba_network_watch.exe`, `NotifyIpInterfaceChange` and unicast address
     notifications, started by the OpenSound Windows host); not yet owner-tested.
     Gossip paths are set up again at once on `network_changed` too
     (2026-11-30): the controlling side offers again, the controlled side
     starts over with a fresh agent and the controller then offers. Both
     came back in about 2 s in a local trace, instead of waiting about 20 s
     for ICE to fail. The media path's own restart is unchanged. A vanished local address marks the connections bound to it
     dead immediately; do not wait for ICE consent to time out.
   - *Remaining per-stream polling (noted 2026-12-01, not implemented).*
     Each receiving `ba_media_session` still scans network interfaces every
     2 s and checks the current Response time on its 250 ms permission
     heartbeat. Route one Device-level OS path-change event to the affected
     media workers; on platforms without a watcher, keep a single shared
     fallback scan rather than one per stream. Apply Response-time changes
     to active workers on a Session event, without reopening playback.
     Keep independent permission revocation enforcement intact.
   - *Signal at once.* Reconnect Reception as soon as the path changes, rather
     than after the old TCP connection times out. Setup messages wait only for
     that reconnect.
   - *Overlap paths.* Built 2026-11-30 (`ba_media_session`): the new ICE
     connection starts while the old one keeps carrying the stream; the
     sender moves the stream to the new one when it connects, then the old
     one closes (sooner if it fails; a third change closes the oldest). Two
     connections exist only during a switch, not as double streams. Sending
     on both at once is not needed for that; the receiver already drops
     duplicates by sequence if redundant streams are ever wanted.
   - *Recover the gap.* Packets lost during the switch are requested again
     (NACK) within the Response time.
   - *Targets.* No audible gap when both networks overlap (Wi-Fi fading while
     mobile data is up). Under about 1 s when Wi-Fi drops abruptly (bounded by
     gathering plus one signalling round trip plus checks). Measure with the
     monitor and phone logs: walking out of Wi-Fi range, Wi-Fi off, airplane
     mode on/off.
   - Later option, only if the measurement needs it: a standby connection
     pre-gathered on the other interface.
2. **Hardware test environment (owner, 2026-11-27).** About 15 endpoints for
   €300–400, mostly second-hand: Android phones, tablets and TV boxes, iPhones,
   Raspberry Pis, mini PCs, USB audio interfaces, HiFiBerry boards, Class-D
   amplifiers, Bluetooth receivers, Chromecast Audio and new microcontroller
   boards. Real speakers make audio quality judgeable, and the mix of devices
   exercises calibration. What each needs from us:
   - *Already works:* iPhones, mini PCs running Windows.
   - *Linux shell (next platform, small):* Raspberry Pi with HiFiBerry or a USB
     interface, mini PCs running Linux, amplifiers behind them. One ALSA shell
     (PipeWire where present) plus a headless Device started by the CLI. No app
     UI is needed; the CLI and the Web UI already work. The Windows shell was
     about 360 lines.
   - *Android (larger):* phones, tablets and TV boxes. Needs an Oboe/AAudio
     shell and an Android host app (OTP runtime, the shared web frontend in a
     WebView, as on iOS). This is most of the endpoints, so it follows Linux.
   - *Outputs of a Device, not Devices:* Bluetooth receivers (the OS output of a
     phone or Pi; their large, variable latency is exactly what calibration
     must measure) and Chromecast Audio (the Cast receiver buffers and times
     playback itself, so Session timing cannot be enforced; a protocol
     experiment only).
   - *Microcontrollers (open question):* they cannot run BEAM, ICE or the
     Session's signed control. Either a nearby Device feeds them over the LAN
     with a minimal timed-PCM protocol, or AtomVM-class runtimes are evaluated
     later. Decide when the boards are chosen.
   - *Multichannel interfaces:* the engine is stereo end to end today. One
     Device driving several speakers needs multichannel output and channel
     routing, which also belongs to the DSP step.
3. **Automatic calibration.** Speaker and microphone calibration under the
   existing Calibration consent: measure each speaker's latency and level with
   a known signal, then correct the Playback Offset and gain per Device.
   Software scheduling is already within a fraction of a millisecond; physical
   speaker timing is not measured yet. This is the step that measures it.
   *Owner, 2026-11-28:* calibration runs on the same DSP computing cluster as
   later DSP, so this step builds the DSP platform and calibration together;
   the DSP processing itself comes later. The owner has a solution in mind;
   first research what already exists. Resume after gossip is the primary
   channel (4c).
   *Side note (owner, 2026-11-28):* the UTC clock (NTP, about 1 ms between
   Devices) is accurate enough for now. Speakers in one small room need much
   less than 1 ms between them (1 ms is about 34 cm of sound path); the
   intent is to reach that by microphone calibration rather than a tighter
   network clock. Calibration corrects constant offsets, so remaining clock
   jitter between those Devices has to be measured as part of it.
4. **DSP and immersive audio.** An object/channel renderer over calibrated
   speaker positions, then reverb experiments. **Open question (owner,
   undecided):** which immersive format to target. Dolby Atmos, DTS:X and
   Auro-3D decoders need licences from their owners; IAMF (AOMedia, royalty-free,
   objects and channels) and ADM/BW64 are open. A renderer built on objects
   works with whichever decoder supplies them.
> The earlier 4b/4c gossip transport below is historical. The current model
> is [the UDP river](ARCHITECTURE.md#session-gossip-the-river).

4b. **One gossip pattern (decided 2026-11-28; built 2026-11-28).** Every gossip
   behaves the same way, with standard building blocks; see
   [TERMINOLOGY.md](TERMINOLOGY.md#gossip-promises-and-observations-2026-11-28).
   - *One record:* `{author, subject, topic, value, revision, at}`, a promise
     (author = subject) or an observation. The message layer keeps the newest
     revision per (author, subject, topic), forwards only what is new and knows
     nothing of meanings.
   - *One rhythm:* a Trickle timer per Device (RFC 6206): it sends only a
     digest of its records, from every 250 ms up to every 3 s, and skips a
     send after hearing k matching digests. A different digest resets it to
     fast and the two sides exchange only the missing records; a newcomer and
     a change spread this way, with no separate handover.
   - *One reasoning:* every rule reads the same exponentially decaying
     aggregate (newer observations weigh more; two half-lives give the
     trend). Per topic only validation, scope (Session-wide or neighbourhood),
     half-life and a small decision function differ. Response time: 2.5 times
     the weighted mean from at least two authors. Reachability (owner,
     2026-11-28): one observation decides, with time, not a count of
     observers. A publisher is gone when a "cannot reach" observation is
     60 s old and nothing newer came since, neither the publisher's own
     promise nor a "can reach" observation. The publisher's newer on-air
     promise cancels every "cannot reach"; a present publisher that sees
     such an observation about itself promises again (a new revision, as
     SWIM's incarnation). When unsure, streams stay open; only the rule
     closes them, each Device its own. Retries stop then and start again on
     the publisher's next promise. Built as one rule for every promise
     others act on (2026-11-28, TERMINOLOGY "Kept promises"): `kept:<topic>`
     names the promise's revision, the author's keeper answers, and an
     unanswered "not kept" lapses the promise after 45 s (OTP's earliest
     `nodedown` with the default `net_ticktime`). Applied to publications.
   - *Removed by it (done 2026-11-28):* `ba_cadence`, the Response time's own
     rhythms and two-minute freshness, publication repeats every 10 s and
     their 30 s expiry, the `current` handover and the per-kind note handling.
   - *Order:* the two pure modules, `ba_trickle` and `ba_observations`;
     Response time onto them; promises and observations in the message layer
     (`ba_gossip`); reachability — all done 2026-11-28.
   - *Open:* how a new Device finds a Session when no Device is on air, if
     Reception lists only publishers. At large scale digests still pass
     through Reception, so the direct control transport (Backlog) belongs here.
4c. **Everything between Devices is gossip, sent directly (decided
   2026-11-28; built: steps 1–3 by 2026-11-29, 4–5 on 2026-11-30).** Two layers: the OTP layer decides and steers the
   whole process and talks to other Devices only by gossip; the audio stream
   layer is passive, opening ports and running audio processes when told.
   Rights, chat, playback requests and stream setup become gossip records
   like promises and observations; there are no other messages between
   Devices. Gossip repairs itself (digests repeat until records agree), so
   its transport needs no reliability: plain datagrams of at most about
   1.2 kB. Before this, every message travelled through Reception, every
   Device polled Reception for present Devices every 2 s, and neighbours came
   only from Reception. Steps:
   1. *OTP-layer transport in BEAM (built 2026-11-28 for gossip).* One
      direct UDP path per neighbour (`ba_direct_path`) with NAT traversal by
      ex_ice (Elixir WebRTC's ICE agent, pure BEAM, Apache-2.0); Reception
      carries only the path setup. Gossip (digest, summary, records) uses the
      path when connected. The setup is each side's `path` promise to the
      neighbour (ICE offer and answer, RFC 8445: the smaller Device ID offers,
      an answer names the agent it answers), so only the newest stands
      (2026-11-28). The Windows build fetches pinned Elixir (2026-11-30). A failed
      path stays closed until the neighbour list names that Device again or
      it offers a new path; `path` promises reach the whole Session, as other
      records meant for one Device do (step 3).
   2. *Every record fits one datagram (decided and built 2026-11-29).* One kind of
      datagram, never split, by us or by IP: each topic's validation limits
      its record to fit (chat lines and board entries shorter, a path promise
      with fewer candidates). A lost datagram is repaired by the next digest
      exchange, as any loss is. Gossip signs and accepts no record over
      1090 bytes, so a sealed message stays under 1200; chat lines hold 800
      bytes, board entries 830, a path promise 8 candidates (640 bytes in
      all). A standard splitting transport (SCTP data channels over the ICE
      path) stays an option if records ever must be large.
   3. *Direct requests become records (done 2026-11-28 except stream
      setup): requests are one `request:<id>` record addressed to the
      Device; chat lines `chat:<id>` (an hour); board entries `board:<id>`
      (a day); privileges and Session settings are records since 4d.
      Still messages: stream setup (its ICE descriptions exceed
      one datagram) and CLI reads.* Originally planned, one kind at a time: playback
      requests and results (addressed records with a short lifetime), chat
      lines, the request board and policy statements, stream setup. Records
      meant for one Device are a scope to settle (PLAN 4b) so they need not
      reach the whole Session.
   4. *Neighbours introduce neighbours (built 2026-11-30).* Peer sampling
      after the Hybrid Partial View protocol (Leitão et al. 2007), simplified:
      an active view of at most 8 neighbours (`ba_session:select/5`) gets
      gossip and direct paths. The passive view is every Device known: met in
      gossip, found through Reception, or heard of through its own `device`
      promise. Gossip already spreads those promises, so the Hybrid Partial View shuffle
      is not needed. A neighbour not heard for 30 s and without a connected
      path is lost: it is replaced at random from the known, and it is not
      taken back for 5 min unless heard again. Audio contracts still cover
      every known Device, not only the active view. Not built: a common
      neighbour relaying path setup (libp2p Circuit Relay, DCUtR). Path
      promises reach a non-neighbour through Reception, or by gossip.
   5. *Reception on demand (built 2026-11-30):* Reception is asked only while
      the active view is empty (joining, or every neighbour lost), at once,
      then at growing intervals up to every 30 s. It is also asked when a
      present Device has been silent for 10 s, at most that often, to tell a
      crash from a quiet Device (gossip sends nothing while records agree). A
      newcomer introduces itself: its gossip reaches the Devices Reception
      named, and they take it as a neighbour.
      Presence ("participants") comes from gossip first. A Device counts as
      present when it was heard in the last 30 s, has a connected path, or
      was listed by a recent look at the Session mailbox. It is gone at once
      when it promises `here: false`, which Leave and shutdown send before
      gossip stops. It is also gone when a look made after it was last heard
      misses it (a crash, found in about 10 s). Reception's push presence
      (watch) was tried and dropped: it follows the whole Device's connection,
      which stays open after Leave. Very large Sessions need Reception to
      return a small random sample (a Reception change, made when size is
      tested).
   Reachability (4b) then means a direct path failed, not Reception's view.
4d. **The invitation is the boundary; privileges are conventions (decided and
   built 2026-11-29).** *Owner:* a Device that goes on air
   acquired that privilege first and is trusted to have it; listeners do not
   check. The invitation link always works and joins everyone who uses it to
   the same Session; expiring links and other guards come later. Accepted
   trade-off: anyone holding the link could ignore the conventions until
   others react.
   - *Kept:* the join proof on every record (the invitation was used), the
     requests, promises and observations, each Device's own consent settings.
   - *Privileges are promises.* A Device asks for a privilege with a request
     to the Session; a Device holding `grant` answers it; the asker then
     promises the privilege it holds (topic per privilege, so the UI shows
     it and requests find holders). Taking one back is a request the Device
     follows. Nobody verifies another Device's privileges.
   - *A kick was a request to leave* (removed 2026-12-02 for Forget and
     Ban; see the section above).
   - *Session settings are small records:* the Session name and Response
     time, newest revision wins.
   - *Removed by it:* the signed policy statement and its `policy` records,
     its ordering, `parent` and the re-applying of lost changes, the member
     and removed lists, privilege checks before acting (publications, removal,
     renaming). Every record then fits one datagram (4c step 2).
   - *Idea for later, not planned:* stopping a misbehaving or malfunctioning
     Device by observation. Any Device (or an automatic detector) observes
     "stop Device X"; each Device acts on it by its own setting (Ask by
     default; automatically only from Devices it trusts). Rejection stays
     above the gossip layer: every record is still kept and passed on, so
     digests agree; a Device only stops acting on X and closes its path.
   - *Built:* privileges as promises (`privileges`, made only by a Device
     that holds or held one), the `privilege` request, kick as the `ended`
     request (the kicked Device also gives up its privileges), the
     `session_name` and `response_setting` records, and the statement
     removed. A Device saves its own lasting records (its promises and the
     settings it wrote) and puts them back, signed as they were, when its
     Session starts again; records by others are not saved. AGENTS.md and
     TERMINOLOGY follow. Checked by hand with real Devices on 2026-11-29
     (see PROGRESS).

5. **Scale (research, unresolved).** Millions of Devices: how streams reach
   listeners (listeners relaying to listeners, a bounded fan-out tree), how
   Reception's random sample bounds introductions, and how DSP could be
   distributed across the Session's computing capacity. Measure fan-out
   before claiming support; do not raise limits instead.
   [Startup neighbour discovery](#startup-neighbour-discovery) bounds the
   contact list and introduction traffic for each join.
   *Owner, 2026-11-29:* Reception must be rethought for a join burst (millions
   joining at once): one Reception is a bottleneck however little it does.
   Directions to research: Receptions sharded by mailbox, or joining through
   Devices already in the Session (rendezvous, as BitTorrent's DHT replaced
   trackers).
   *Owner, 2026-11-30:* gossip about what is published is fine at scale,
   because every Device uses the same record. Observations belong to everyone
   too, but millions of Devices do not need a measurement from each. Thin
   them when scale is measured: a bounded random sample of reporters, or
   averaging inside gossip (push-sum). Response time already skips a report
   when two others agree. Stream setup (`listen:`, `stream:`) is per pair
   and already travels only between the two Devices (2026-11-30).
6. **Code follows the Device model (owner, 2026-11-29).** The model is
   Devices that talk in gossip, directly or through Reception; there is no
   Session entity, Manager or master clock. A Session is only the namespace
   of one invitation link (its secret, gossip records, envelope key and
   Reception mailbox), which is what `ba_session_scope`/`ba_session_*`
   means. The code is small (about 6 700 lines of control Erlang, 1 900 of
   Erlang audio control) but some names and one duplicated path predate the
   model. The refactor (owner 2026-11-29: one folder per part, only the
   newest format of everything, identity storage stays) follows
   [CODE_LAYOUT.md](CODE_LAYOUT.md) step by step; all ten steps and the
   cleanup pass after them are done (2026-11-29). What remains is below.
   - *Standard building blocks.* Done 2026-11-29: scoped names are in
     Elixir's `Registry` instead of `global` (ONE_MESSAGING_PATH step 1).
     Metrics, if they grow, through the BEAM ecosystem's `telemetry` instead
     of own counters.
   - *One messaging path. Done 2026-11-30.* Everything between Devices is
     a signed record; the link protocol is gone. Shared state is gossip.
     What concerns two Devices only is a direct record, sent to its subject
     and never kept: stream setup (`listen:`/`stream:`, resent until
     answered) and read answers. Reads themselves are `request:` records
     ([ONE_MESSAGING_PATH.md](ONE_MESSAGING_PATH.md)).
   - *Partial view.* Gossip state, the snapshot's `members` and
     `ba_monitor` cover every Device; with millions none may. Part
     of item 5.
   - *Open owner question: a leaked link.* The link is the boundary and
     privileges are unchecked promises (4d), so any link holder can claim
     `grant` and `ban`, and the link cannot be revoked. Outsiders cannot read
     or forge anything (envelope key and join certificate). If this should
     change, the creator key in the link allows privilege grants that chain
     to the creator and that every Device checks itself, with no registry.

7. **Operations wait for the privilege they need (owner, 2026-11-29; design
   later, once the rest is in place).** Core idea: an operation that needs a
   privilege or consent this Device lacks asks for it automatically, and
   otherwise the UI says plainly which one is missing. The same chain covers a
   Session privilege (the request goes by gossip to everyone; someone may
   answer at once or much later) and this Device's own consent (Speaker on Ask:
   pressing the speaker puts the approval under the bell; approving opens the
   speaker). Throughout, the original operation ("open the speaker") waits for
   the privilege and runs if it arrives. Open: what happens when the user
   changes their mind meanwhile (cancel, a late approval, a changed setting);
   how long a waiting operation stays valid; which privilege to ask for when
   several suffice; which operations run automatically and which only obtain
   the privilege (never Ban). First step: list every UI control that
   needs a privilege or consent and how its chain resolves today. ON AIR
   already asks for `on_air`; the rest are disabled with a hint.

8. **How music sources connect (owner, 2026-11-29; research).** A Mac playing
   YouTube or Music sends it straight to its own speakers, while the capture
   sends it to the other Devices, so the source Mac does not follow the
   Response time and is ahead of everyone else. Goal: capture the audio into
   the system completely and play it everywhere, the source Device included,
   at the Session time. Find out how: an OS-level virtual audio driver (as the
   output device apps play to), muting local output during capture and playing
   the Device's own stream back through the engine, or per-platform
   equivalents (macOS Core Audio tap / audio server plug-in, Windows WASAPI
   loopback, iPhone broadcast extension). Weigh installation and signing,
   latency, and commercial redistribution terms.

## Decisions in force

- **Erlang decides, the engine executes, audio stays native.** No PCM or
  encoded audio through Erlang. One engine (C++: libjuice ICE, libsrtp, FLAC,
  libsamplerate, NACK) with a thin shell per platform; one transport,
  `engine_flac_srtp_v3`, stereo FLAC only. See [AUDIO_ENGINE.md](AUDIO_ENGINE.md).
- **Resample once, at the player (2026-11-28).** A stream keeps its capture
  device's rate; the sender reports where its frames sit on the Session
  timeline in RTCP sender reports, and each player converts once to its
  output. Packets stay 192 frames: larger lossless blocks exceed a safe
  datagram size.
- **Drift is slewed; discontinuities re-position (2026-11-27).** Clock drift is
  followed by the sender's line and the player's resampler (at most 1000 ppm).
  A hole of more than 5 ms in a device's timeline, or an error over 20 ms,
  re-positions at once. **Never a cut (owner 2026-11-29):** a re-position
  forward crossfades (20–100 ms, growing with the skip); one back fades out,
  waits silent and fades in where it stopped, so nothing plays twice; starts,
  stops, gain and mix changes fade or ramp (AUDIO_ENGINE.md).
- **Continuous media follows the shared Session schedule.** Sample positions
  and explicit Session-time mappings decide playback; arrival time does not.
  Each Device reads UTC itself; Session time is UTC.
- **Response time:** Automatic starts at 1,500 ms and follows the slowest
  fresh listener average plus a logarithmic margin. Five seconds of analysis
  settle startup or a rise. A decrease must hold for ten seconds. See
  [Session time](SESSION_TIME.md#response-time).
- **No Manager; boards and gossip (2026-11-19).** Devices first meet through
  Reception, which is first contact only (4c steps 4–5, 2026-11-30): a
  sticky random sample of at most 32 asked while a Device has no neighbour. Signed, grow-only request boards; signed promises
  and observations (4b). Every Session message is
  sealed end to end. A join certificate signed by the invitation key proves
  admission per request; there is no membership list.
- **Need-to-know Sessions.** No Device needs to know or reach everyone. ON AIR
  Devices push "subscribe to my audio" and "open your speakers"; listeners do
  not discover sources. Routine checks stay on relevant peers and active
  streams; Session-wide reads belong to the CLI.
- **Devices tell, they are not asked; gossip only on events (owner,
  2026-11-28).** New information enters gossip once, when it happens; nothing
  is broadcast on a timer and nothing is sent twice. A Device's public facts
  (name, playback-control offer, audio error) travel in a signed `device` note
  when they change, and the current note is handed once to each Device it
  meets (not forwarded). Direct reads are only the consent-gated CLI
  reads of private diagnostics and logs. Timed sends that remain are listed
  under Backlog, Cleanup.
- **One Device request/approval pipeline.** The executing Device authenticates
  the requester, checks rights and local consent, approves manually or
  automatically, then acts. Signatures and evidence are verified for each
  request; verification results are never cached.
- **Session, Device, privileges** (`grant`, `on_air`, `ban`); no roles.
  Holding the invitation link is enough to participate; links last forever.
  Leave keeps privileges; a banned Device ID is refused until Unban.
- **The speaker follows the Session until the person takes it over (owner,
  2026-11-30).** On Always, the speaker plays by itself when another Device
  goes on air and is off when nobody is: subscriptions close with the last
  offer. Pressing the speaker or mic button means the person controls it:
  its choice becomes Ask and stays Ask while it plays, and turning it on is
  their consent. Always in Settings hands it back (and unmutes the speaker).
- **Device consent is the user's own:** Always / Ask / No per use. Calibration,
  Processing and Inspect are separate consents; Inspect gates private
  diagnostics and log reads.
- **Rights are signed grants held by the requester (decided 2026-11-19, not
  built).** An approval is signed and given to the requester; switching to No
  refuses future requests only; only a ban ends a grant. Current code
  still uses a shared statement where No revokes.
- **Playback continues in the background and when locked, on every Device;
  joins never interrupt other Devices' playback.**
- **OTP ownership is mandatory.** A native stream stops when its owning OTP
  process stops; the engine is linked to its owner.
- **Every Device behaves the same** regardless of platform: one Device API,
  one settings file, one CLI (`beamaudio`, `.cmd` launcher on Windows).
- **One default way; cleanup in passes.** No alternative methods, fallbacks or
  compatibility paths. Breaking compatibility is accepted.
- **Shared frontend.** Web, macOS, iOS and Windows render the same assets; page
  zoom scales only the page area (2026-11-27).
- **Reception only when nothing else works (owner, 2026-11-28).** Gossip is
  the Session's primary channel for information; Reception only lets a Device
  into the gossip. Reception is not a central server but the necessary evil that lets Devices reach each
  other across firewalls and NATs. It has two jobs: first contact (a Device
  with no neighbour gets a few Devices present now) and carrying setup
  messages until a direct connection exists. Everything else, gossip, rights,
  chat and requests, travels on direct connections between Devices, and a
  running Session goes on without Reception while a Device has a neighbour.
  Reception stays a small opaque service.
  *Owner, 2026-11-30:* Reception is only for the first connection to one
  Device of the Session. Once a joining Device reaches one, everything else
  goes through Devices: introductions, path and stream setup to others
  (relayed by a neighbour), chat history and presence. Done 2026-11-30:
  records for a Device without a direct path go through a connected
  neighbour. Reception carries the first connection (a
  path still being set up, a Device that reached this one through
  Reception) and everything when no neighbour is connected. Still through
  Reception: the mailbox look when a present Device goes silent, and the last
  words of a stopping Device.
- **Chat is ephemeral and minimal (owner, 2026-11-30).** It is not a chat
  application: it helps testing and lets installers of a large system talk.
  Lines live only in the running Devices' memory, at most an hour, and are
  never saved, so the chat ends with its Session. A new line enters the river
  once; nothing repairs a loss and a Device that joins later does not get
  earlier lines (owner, 2026-12-01). If saved or delivered chat is ever wanted,
  embed an existing service (Signal or similar) rather than building one.
- Crash notices stay visible in chat; engine crash reports are posted in full
  during development. Version on every home page: `0.<OpenSound commit count>`.

## Platform audio

| Platform | Playback | Microphone | System audio (ON AIR) |
|---|---|---|---|
| macOS | Core Audio | Core Audio | process tap, excludes all engines |
| iPhone | RemoteIO | RemoteIO | system broadcast (upload extension) |
| Windows | WASAPI | WASAPI | process loopback, excludes its own engine |
| Android, Linux | — | — | planned (Oboe/AAudio, PipeWire/ALSA) |

Track requests (Next/Previous) work only with Music on macOS.

## Known issues

- **Locked iPhone misses the next broadcast.** In two tests, the locked
  iPhone failed to resubscribe after Off Air → On Air. The unlocked phone
  resumed, and the result followed screen lock across iOS versions. The
  receiver keeps native output open during reconnects while a publication
  exists. Off Air removes the last publication and releases that hold.
  Check whether the app is suspended during that gap and how it restores
  playback when foregrounded.


- **Verify Automatic Response time on real Devices.** Compare per-Device
  late packets and audible transitions with local and Wi-Fi listeners. Check
  startup, a sudden delay increase and a sustained decrease.
- **Verify neighbour recovery on live networks.** The Device now preserves its
  scheduled search when it accepts an inbound neighbour and remains below
  target. The returning-Device peer-admission check passed on loopback.
- Handover after a network change is slow (see Next 1).
- Opening Chat disturbed playback even on Wi-Fi, and the HTML UI froze for
  several seconds (2026-11-20). Cause unknown, not reproduced since; confirm
  whether it still happens before investigating.
- Windows: output stays on the device that was default when playback started.
  A second Device's engine on the same PC is captured by ON AIR.
- Windows integration baseline (2026-11-20): 17 passed, 8 failed, 10 macOS-only.
  Stale integration assertions and multi-Device timeouts need reconciling.
  Two unit tests assume macOS or call a removed function (PROGRESS 2026-11-27).
- **Packaged Mac deployment target.** The app advertises macOS 14.2, but
  its bundled OTP executable and the `libei` archive used by the audio
  engine have a macOS 27.0 deployment target. Use OTP and `libei` built for
  the advertised minimum, then verify the app on that macOS version.

## Backlog

**Cleanup (remaining passes).** erlfmt + elvis, one module per concept; the
`dsp` consent that gates nothing (revisit with Processing);
`audio_automation=false` observer states; test-only exports; PROGRESS.md
condensation. Noted 2026-11-28, not fixed yet (owner: note only):
- Docs to rewrite rather than patch: `RECEPTION_PROTOCOL.md` (names fixed
  2026-11-29, the rest not re-checked).
- The engine's `test_loss` drops packets with `std::rand` on the packet
  thread; loss could be simulated by the OS (`dnctl`/`pfctl`, `netem`) instead.
- Timed sends left after the 2026-11-28 gossip check (decisions open):
  publication notes are re-sent every 10 s and expire after 30 s, which is
  also how listeners notice a publisher that vanished without withdrawing;
  Response-time batches are gossiped every 0.25–2 s while playing; the
  metrics monitor asks for meter notes at most once a second. Outside gossip:
  (the hello every 10 s to each subscribed publisher went with
  ONE_MESSAGING_PATH step 4; Reception lookups every 2 s went with 4c step 5),
  and a check-in every 2 s until a policy arrives.
  Flooding itself delivers each note once per neighbour link (deduplicated by
  ID); Plumtree (epidemic broadcast trees) is the established way to cut that
  to about one copy per Device.
- Pending approvals still live in two places (the signed board for rights,
  Device configuration for resources); unifying them is the Rights item below.

**Rights.** Requester-held signed grants; unify pending request state; time-limited
grants; per-Session trust differences; boards as replicated logs so a returning
`grant` holder sees requests made while offline; Ban.

**Audio.** Mac ON AIR from chosen apps only (a process tap of selected
applications); follow default-device changes on every shell; a playback test
with a known tone started and stopped by the test (counters alone can pass for
silence). TURN: see Now.

**Battery (iPhone; estimates from the code 2026-12-06, not measured).** A
held input costs almost nothing: libjuice consent checks every 4–6 s,
STUN keepalive every 15 s, the media session's 250 ms Erlang heartbeat, no
audio packets and no decoding (one shared receiver per SSRC). The parts of
the spare-input idea above are all small; rotating spares costs one
connection setup each time, fine every few minutes. Likely real costs: the
Wi-Fi radio receiving 250 packets/s (4 ms packets keep it from dozing; larger
packets would trade latency for battery), the engine's packet thread waking
every 2 ms (`ice.wait` in `engine.cpp`) even when nothing plays (check
whether it runs while the Session is quiet), decoding and output of the
playing stream, and the screen. Measure with Xcode's Energy Impact gauge and
Instruments (Energy Log, Time Profiler, Network) on a real iPhone: idle in a
Session, listening, listening with three inputs, and in the background.

**Response-time reports grow with Devices² (built 2026-12-06; verify).** A
Device more than 25 ms faster than a recent report now stays quiet (see
[PROGRESS](PROGRESS.md#quieter-response-time-reports--2026-12-06)). Check at
100 and 150 Devices that `response` gossip drops and the missing frames heard
at 100 go away. Trade-off: each Device's `measured` average now covers only the
slow reporters.

**Topology.** Clock master on an ON AIR Device: see [Playback clock](#playback-clock-owner-approved-2026-12-01-measure-first).

**Store distribution and invitation links (2027).** https invitation links on an
owned domain (Universal Links, App Links, Windows App URI Handlers) with a
landing page (`OpenSound/src/Apps/InvitePage`) and a `beamaudio://` fallback;
App Store (owner, in progress), Microsoft Store (MSIX), Google Play (no Android
app yet).

## OpenSound iOS — App Store release tasks

1. **Privacy manifest:** bundle `PrivacyInfo.xcprivacy`; declare data
   collection and required-reason APIs.
2. **Erlang/OTP:** bundle upstream copyright, licence and third-party notices.
3. **Engine libraries:** collect notices for libFLAC, libsrtp, libsamplerate,
   cpptrace, libjuice (MPL-2.0), nlohmann/json and OpenSSL's libcrypto.
4. **Attribution:** make complete third-party notices accessible in the app.
5. **Verification:** build a Release archive, inspect binaries/resources and
   generate Xcode's privacy report.

Reference: `OpenSound/docs/iOS/RELEASE_LICENSE_AUDIT.md`.
