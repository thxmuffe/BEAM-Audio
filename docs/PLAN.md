# BEAM Audio, Device and Swarm plan

## Even loudness of calibration sweeps

A Device remembers how loud each of its speakers measured, and gives the quiet
and loud ones their own gain in the next round so that all sweep at about the
same level (owner, 2027-01-02). The gain applies to calibration sweeps only,
never to music or the Session volume. Built: the levels are saved as
`calibration_trims` in the Device's settings file; not yet tried on real
Devices.

## Show which Devices an AI drives

Next to the speaker and microphone icons, a Device shows an AI badge while an
agent drives it or `/ai` runs on it, so the owner can tell it from their own
(owner, 2027-01-02). The Device says so itself: a CLI Device is told at start,
and `/ai` sets it while it runs. Not built.

## Realtime Torrent

Realtime Torrent is the proposed framework for applications where Devices
cooperate directly. **Swarms** connect peers and distribute instructions.
**Streams** deliver time-sensitive payloads. **Devices** decide what work to
accept and perform using their local capabilities.

BEAM Audio is a Realtime Torrent audio engine. It adds audio encoding,
processing and scheduled playback. A Session acts as one instrument. The
application specifies what to play, where and when. Each Device does its
part. Playback should never depend on collecting a complete graph.

This describes the intended boundaries. Stream building still lives in Audio.
Reception helps peers find each other. [Protocol comparisons](SWARM-COMPARISON.md)
distinguish implemented mechanisms from research references. A million
Devices remains a scale target.

## Now

### Linux audio — 2027-01-01

[Playback, capture and channel alignment](AUDIO_ENGINE.md#linux-audio-software-plan)
remain on hold pending confirmation of the target devices. Track observed
support in the [compatibility list](COMPATIBILITY.md). Keep the two
repositories and pause broader software architecture work.

### Software readiness

1. **Done.** BEAM Audio depends on the [Swarm OTP application](../src/Swarm/README.md#standalone-otp-application).
   Core release and local lifecycle checked. Verify mobile and product packaging
   on their next builds. Preserve the complete shared Git history in both
   repositories when separating Swarm later.
2. **Open, deferred.** Should physical volume buttons change local volume
   alone or also step Session volume? If linked, how can users adjust
   each separately? Keep current behaviour while this is open.
3. **Opt-in.** AVOIN starts audible Solfeggio rounds for new eligible
   neighbours. Two simulated Devices applied a round. A synthetic solver
   check covered ten outputs across two groups with a shared reference.
   Real coverage, perceptual masking, motion and drift detection remain open.
4. **Headless.** Session restoration and remote control have local checks.
   Android service reattachment compiled. Verify cold boot, saved Session
   return, speaker state and network recovery on the target.
5. **Local playback passed.** Late join, broadcast return, primary path
   failover and automatic response time worked with silent outputs.
   Check actual sound, local provider preference across networks and
   speaker-to-microphone timing on physical Devices.

Check repeatability and audibility on physical Devices.
See [progress](PROGRESS.md) and AVOIN docs/internal/PLAN.md for limits.

## Deferred large-Session work

Keep the [largest live Session](PROGRESS.md#largest-live-session-azure-in-two-subscriptions--2026-12-29)
as evidence for future scale work. Resume when needed.

1. **[T-Man and application-defined neighbourhoods](NEIGHBOURHOODS.md).**
   [Repair trials](SWARM-COMPARISON.md#repair-with-and-without-ranking)
   found no fresh evidence for spare IDs. Try one ranking function for
   formation, repair and ongoing optimization. [Cold joins](SWARM-COMPARISON.md#initial-formation) lack evidence too.
   [Proximity](SWARM-COMPARISON.md#application-proximity-at-join) improved locality
   but often slowed joins. [One nearby root](SWARM-COMPARISON.md#one-nearby-root)
   lost the locality gain. Keep ordinary formation as the default.
   Recipient recommendations are opt-in. [Read-only proposals](SWARM-COMPARISON.md#ongoing-proximity-observations)
   persisted but concentrated on a few targets. [Capacity](SWARM-COMPARISON.md#reciprocal-preferences-and-capacity)
   blocked almost all first choices in one run. [Three choices](SWARM-COMPARISON.md#second-and-third-choices)
   improved disjoint pairing in a fresh run. [Offline four-party swaps](SWARM-COMPARISON.md#four-party-swaps)
   go much further, given one temporary extra link during setup. A
   [design](NEIGHBOUR-SWAPS.md) uses it. Only the exchange is built, unit tested
   and not connected to Devices. Audio reports the links it uses. A live swap needs distances
   from somewhere first. In large Sessions each Device's physical location is a natural thing
   to rank by; the replays use simulated regions. See [handover](HANDOVER.md).
   Keep [memory-only sticky labels](NEIGHBOURHOODS.md#separate-experiment--sticky-labels)
   separate. Include [fixed-roster reads](PROGRESS.md#learning-routes-from-collection-replies)
   when comparing changed topologies.
2. **A large report says nothing about most Devices** (80 of 353). `report --ui`
   now reads a little from every Device first, and `report --summary` asks them all
   ([measured](PROGRESS.md#a-summary-answered-by-every-device--2026-12-30) with 100
   local Devices). Neither is measured in a large networked Session.
   Standalone graph collection no longer discovers names or waits for all
   referenced neighbours. Next use [self-paced notices](REPORTING.md) to
   bound replies and collector state. Keep single-Device inspection direct.
   Review Session-wide `kept:` feedback separately before changing playback.
3. **Automatic response time fell to 200 ms**, which did not play. A cause is
   [fixed](PROGRESS.md#no-lowering-while-a-listener-is-silent--2026-12-30), unit
   tested only. Check it against a large Session's report.
4. **The home network's own source is not preferred.** A home Device took audio from
   another continent with its neighbour beside it. By the code, the preference only
   chooses between the two sources a listener already holds, so a local neighbour
   that was not one of them is never tried. Graphs show local paths as `direct`, so
   they cannot say whether the path was recognised. **Implemented, unit tested only:**
   a listener with no local source asks its local neighbours, trades the standby for
   one and switches when its copies arrive within 50 ms of the current ones. Of two
   without a local source only the higher ID takes from the lower. Verify with a
   Session that spans two networks.
5. **Some Devices do not join a large Session.** In several Azure regions the last one
   to five of 14 had no path after ten minutes. Cause unknown.
6. **The pages:** the graph crashes with this many Devices and lists stay stale. The
   graph page now rests after each read and rewrites only changed cards, and the
   screen feed rests as long as its last build took. Neither the crash nor the stale
   list has been reproduced or retested in the apps.

## Architectural renewal backlog

Defer topology experiments, alternative libraries, distributed reporting,
shared-VM comparisons and further Azure runs until the room needs them. Original step identifiers still refer to
their own sections. Keep changes reviewable one step at a time.

1. **[Two overlays](OVERLAYS.md) documented.** Keep control discovery and
   media delivery separate. Later interfaces remain proposals.
2. **Assessment and topology.** 2a implemented and replayed locally.
   2b implemented locally with provisional decay and freshness thresholds.
   T-Man ranking is opt-in on repair. Formation has a separate opt-in mode.
   Optimization has read-only local observations and an offline swap replay.
   No live neighbour is replaced. Preserve the outside link. Keep experimental spare exchange optional.
3. **Audio distribution.** Separate provider eligibility, path comparison and
   switching. Compare independent backup paths and upstream timeliness before
   extending discovery. Review contracts and signalling for indirect providers.
   Prove [overload tolerance](#tolerating-overloaded-devices) locally with
   impaired providers and healthy listeners before claiming continuity.
4. **Connectivity.** Resume [original 5d–e](#replaceable-swarm-components).
   Compare Iroh and ExICE for control links using the same peer decisions.
5. **Messaging.** Resume 5f–g. Compare broadcast, repair and convergence
   separately. Retain the current per-author trees as control. Evaluate
   GossipSub and iroh-gossip, then audit audience, retention and greeting costs.
6. **Distributed services.** Verify [bounded level pages](PROGRESS.md#recent-samples-and-bounded-level-pages) across updated Devices.
   Work shared among Devices uses [cheap Sessions](#cheap-sessions-manager-built).
   Report collection has a
   [single-collector sample](REPORTING.md) on the existing Watch.
   [500 silent Devices](PROGRESS.md#500-silent-devices-on-loopback-2026-12-31)
   [heard all 20 simulated problems](PROGRESS.md#healthy-replies-yield-first)
   with healthy replies yielding first. [Native playback under load](PROGRESS.md#native-playback-during-a-problem-watch)
   showed no measured Watch penalty locally. Next compare Watch off/on/off
   on physical Devices over Wi-Fi before considering three collectors. Holding Session-wide reporting is an accepted outcome, as sharing
   audio is the purpose.

Keep [Device extraction](#device-extraction), the
[phone retry check](SWARM-ROUTING.md#phone-test-of-the-retry-27-december-2026)
and [VM comparison](#multiple-devices-in-one-beam-vm) open. Product plans
remain in AVOIN under `docs/internal/PLAN.md`.

## Replaceable Swarm components

Work through these steps one commit at a time. They refine the
[Swarm extraction](#extracting-swarm) below. Keep the current protocols,
native audio and OTP supervision order as the baseline.

1. **Neighbour policy.** Keep state in the Session process. Separate decisions
   from the code that contacts peers, sets timers and publishes changes.
   - **1a. Done.** Extract admission capacity, reservations and the
     choice of repair after path loss. Test crossed requests, restoration
     after replacement, lost probes and duplicate disconnects.
   - **1b. Done.** Separate candidate selection and search progression from
     Reception lookup, probes, introductions and retries. Preserve initial
     branch quotas, deadlines, failed-contact ordering and backoff.
   - **1c. Done.** Replay join, departure and recovery events against the existing
     policy without live sockets. Keep admission distinct from link health.
2. **Link interface.** Preserve the fast send path, diagnostics, identity and
   sealed packets.
   - **2a. Done.** Put ExICE behind connect, close, send, status and link events
     in `swarm_link`. The setup offer/answer rules moved with it.
   - **2b. Done.** Separate discovery from signalling. The path owner hands out
     and accepts setups without knowing that Reception carries them or supplies
     the relay servers.
   - **2c. Done.** Owner confirmed network mobility. The earlier Response
     time above 5 s remains a separate measurement question.
3. **Implemented locally. Protocol negotiation and groups.**
   - **3a–b.** [Signed offer and selection](protocols/neighbour.cddl) for one
     optional player protocol, with refusal and older-peer handling.
   - **3c–d.** Select direct neighbours and freeze membership in an immutable
     [snapshot](SWARM.md#negotiated-neighbours).
   - **3e.** Calibration uses the group. Still to verify on hardware with
     mixed builds and a player without a controller.
4. **Route discovery.**
   - **4a. Done locally.** Extract bounded search, duplicate suppression,
     pacing and path validation into Swarm. Audio keeps feed selection,
     capacity, recovery and standby promotion.
   - **4b. Done locally.** Replayed two-hop stream discovery and recovery
     with a replacement provider. Each relay confirms its own usable feed.
   - **4c. Done locally.** [Discover indirect Devices and read a frozen
     group](SWARM.md#indirect-discovery-and-group-reads) using learned routes.
     Discovery samples at most 16 candidates. Verify live multi-member delivery
     and coverage before extending calibration beyond one hop.
5. **[Compare alternatives](SWARM-COMPARISON.md).**
   - **5a. Control updated.** Fixed negative-clock contact ordering, traced
     expiry and backoff, then added one bounded contact refresh. Repeated
     the four-neighbour baseline. Normal-target recovery remains open.
   - **5b. Implemented experimentally.** [Spare exchange](SWARM-COMPARISON.md#5b-experimental-spare-exchange)
     is opt-in. The bounded Reception refresh remains the default.
   - **5c. Done.** Spare exchange saved a few Reception lookups when most Devices
     left and made nothing clearly faster. It stays off by default.
   - **5d–e.** Prototype Iroh control links and compare with ExICE.
   - **5f.** Compare iroh-gossip with current broadcast and repair.
   - **5g.** Audit topic audiences, retention and greeting costs.

As touched, move resource decisions and preferences to Device, tabs to Apps,
and playback reporting and descriptions to Audio. Preserve relay compatibility
for existing signed rights. Defer Reception infrastructure changes until measured.

## Device extraction

1. **Reviewed.** Map startup, state, rights, hardware and extension points.
2. **Reviewed.** Compare WoT, Matter, OCF, protocol negotiation and OTP.
3. **First interface implemented.** Local start, stop, describe and invoke
   reuse existing providers. Two Devices can expose different commands.
4. **In progress.** Default and scoped Devices now share provider validation,
   startup order and late command registration. Keep handles and wire names.
   Compare separate OS processes in the next VM regression run.
   - **Done.** Device composes and dispatches public commands. Standalone
     Swarm handles its own operations without importing Device.
   - **Done.** Separate [host services](DEVICE.md#vm-and-device-lifetime) from
     Device workers while preserving the OTP restart and shutdown order.
   - **Done.** Separate [rights and consent](DEVICE.md#membership-rights-and-local-consent)
     from audio resource policy. Keep the existing Swarm record and token owners.
5. **Done.** [Audio as a Device application](DEVICE.md#audio-as-a-device-application)
   owns response time, emergency silence and broadcast consent across Sessions.
   - **Done.** Declare [enum parameters](../src/Device/README.md#enum-parameters) for rights and consent.
6. **Verified in a simulated room.** Solfeggio through the Device API,
   including a [speaker-only participant](DEVICE.md#an-extension-in-practice).
   Before hosting full Audio Devices together, resolve the duplicate
   readiness command and scope the controller and audio worker per Device.
7. **Deferred.** Extend the [simulated refrigerator](../src/Device/README.md) with a
   supervised provider.
8. Specify capability discovery and version negotiation separately from rights.
9. Compare candidate libraries with the current implementation one at a time.

Keep a replacement only if it simplifies the code and improves measured
large-scale performance. Compare small sessions too. Match host, VM placement,
topology, network conditions and workload. Measure join and settlement time
separately, failed joins, recovery, p95/p99 request latency, CPU, peak memory
and traffic per Device. Include integration and maintenance costs. Measure
audio delivery separately with audio enabled. Keep the current implementation
as the control.

## Extracting Swarm

Target [architecture](PROTOCOL-ARCHITECTURE.md) and [Erlang interface](SWARM.md).
Review one step at a time. The first read spans steps 1 and 2.
Keep BEAM Audio running through each step. Preserve invitation links, existing
Session IDs, rights, return behaviour, CLI contracts and native media paths.

1. **Specify and trace one request (done in a fixture).** Follow an existing [read and reply](../src/Swarm/session/gossip/swarm_gossip_send.erl) over A–B–C. Document what happens if B leaves, the request expires or two replies arrive. Write down what the caller must know. Apply the same contract on paper to the 20-speaker case. Keep the existing wire format.
2. **Introduce the Swarm API and hide return routing.** Implement a peer and the whole swarm first. Move one existing caller behind the contract without changing delivery. Today the first incoming hop is stored with a request. Keep that short-lived mechanism as the baseline. Compare it with a bidirectional stream to a known endpoint and, separately, a routed query implementation such as Zenoh. A direct stream still needs discovery and cannot by itself collect multiple replies. Measure state per outstanding request, bytes, expiry cleanup and success after link loss. Never retry a non-idempotent action blindly.
3. **Isolate connectivity and negotiate one role.** Move join, leave, discovery and link recovery behind a swarm handle. Keep tab management, audio consent and playback lifecycle in BEAM Audio. Separate link lifecycle from neighbour policy. Specify bootstrap, versions, refusal and older-peer behaviour with [CDDL](protocols/neighbour.cddl) and examples. Exercise an optional capability on one link before forwarding it. Compare Iroh with ExICE only at this boundary. Keep existing wire identity and rights.

   [Multiple Devices in one VM](#multiple-devices-in-one-beam-vm) use the
   same worker code regardless of placement.

4. **Improve neighbour and route selection.** Use bounded exploration and accumulated path measurements beyond one hop. Prefer stable improvements and independent backup paths. Preserve outside contacts for partition recovery. Use HyParView and Plumtree as references. Move generic signing, publication and repair behind Swarm while leaving audio topic meanings with BEAM Audio. Migrate one gossip operation and one stream provider search independently. Compare with current first-available selection under the same conditions.
5. **Prove shared work.** Do it through [cheap Sessions](#cheap-sessions-manager-built),
   not group algebra. Run the silent cinema case with a missing speaker,
   duplicated replies and a changing route, and support mixed versions
   explicitly. Only then extend calibration planning and execution.
6. **Add spatial selection and visualization.** Start with a local 2D floor plan, explicit speaker assignments and position uncertainty. Evaluate Voronoi cells for coverage previews and Delaunay edges for nearby candidates. Expose points, polygons and edges in the same coordinate frame to the UI. Draw measured connectivity and actual stream routes separately. Keep manual assignments authoritative. Geometry alone cannot determine acoustic coverage or link quality.
7. **Scale Reception when evidence warrants it.** First restore the correct mailbox after owner restart, distinguish lookup and setup failover, and bound lookup and presence work. Compare NATS for inter-worker signalling only when splitting a single busy swarm across workers. Keep direct peer traffic independent.
8. **Prove independent use.** Swarm is a separate OTP application inside BEAM-Audio. Check that the warehouse example can use discovery and request/reply without audio, AVOIN or an external broker. Preserve the two-repository build. Retire compatibility wrappers only after all callers have moved.

At every step, compare behaviour against the existing implementation. Keep the
wire unchanged until a separately reviewed protocol revision is necessary.
Library comparisons, spatial features and infrastructure work are independent
of packaging. They need not delay extraction. See the [evaluation criteria](PROTOCOL-ARCHITECTURE.md#how-to-decide-whether-to-reuse-a-library).

## Multiple Devices in one BEAM VM

The host decides placement. Device code should work the same alone and
alongside other Devices. Keep the existing default Device for app and CLI
callers. [Local API and limits](../src/Swarm/README.md#local-device-handles).

1. **Done.** Introduce Device handles and scoped execution.
2. **Done.** Isolate identity, settings and optional persistent storage.
3. **Done for Device services.** Scope worker registrations, ETS, publications
   and permissions. Keep the VM monitor and OS configuration outside these workers.
4. **Done.** Scope Session trees, names, tables, connected peers and cleanup by
   Device. Carry both scopes into asynchronous work. Verify identical Session
   IDs can coexist and closing one Device leaves the other intact.
5. **Done locally.** Scope Reception connections, TURN credentials and relay demand by Device.
   Verified ICE and STUN on shared loopback. External NAT and TURN remain untested.
6. **Done locally.** Two silent Devices exchanged requests over real loopback
   paths, left, rejoined and recovered after a Device restart.
7. **Done for silent Devices.** The CLI can [share a VM](../src/Apps/cli/README.md#shared-vm-tests).
   Keep separate VMs as the default. Audio and the Monitor use separate VMs.
8. **Next.** Compare 50 Devices in one VM with
   separate VMs before testing larger Azure deployments. Keep hardware and
   independent clock tests on separate hosts.

## Removing Swarm dependencies on Audio

Work in reviewable steps within the two source trees. BEAM Audio assembles the
application. Swarm owns networking. Keep wire formats, permissions, CLI responses
and lifecycle ordering stable. Recheck the [dependency baseline](../tests/Swarm/control/swarm-audio-baseline.txt)
after each step. Count module pairs, not individual call sites.

1. **Done.** Separate inspection and monitoring. Keep peer names, join history, network
   state, transport counters and request delivery in Swarm. Use the existing
   configured providers for application reads and reports.
2. **Done.** Move combined Device state and summaries to Audio. Keep a network-only view.
3. **Done.** Move application chat commands and configuration policy to Audio.
4. **Done.** Separate runtime and network sampling from audio and playback clock sampling.
5. **Done.** Compose the Device API from network and application commands.
6. **Done.** Keep the combined CLI and isolate generic networking commands.
7. **Done.** Separate application startup, supervision and teardown. Check configured
   gossip owners, registered workers and shutdown order outside static xref.
8. **Local check done.** Compile without Audio and test basic operations.
   Defer peer discovery and recovery checks until the multi-Device work.

## Core validation still open

Test graph collection in a real Session of several hundred Devices. Answers are
spread by the number of Devices each has heard, which is unknown in roughly the
first half minute after a mass join. A graph of 1,000 Devices needs most of a
10-second collection, so give it longer.

Measure time to first recent levels per Device and older stream coverage in a large Session after rebuilding the CLI. Compare freshness and timeouts with the same three-worker limit before increasing concurrency. Coordinate the proposed native directory move with the Windows driver integration.

Verify playback, microphone and system capture on hardware after the native engine split. Check volume keys and output route changes on each hardware adapter.

Focus cleanup on Erlang and C++. Check finite choices for internal atoms or enums and keep wire conversions at the boundary.

Local healthy and late-join tests showed no consistent savings. Before considering
buckets, measure sparse differences in large inventories under controlled loss,
including repair bytes per Device-minute and time to recover missed settings.

## Tolerating overloaded Devices

Owner's requirement, 2026-12-29. Steps 1–4 implemented locally. A Device that is stuck, slow or flooded
must not disturb the others: healthy Devices go around it. The reason is the
[overload with 431 Devices](PROGRESS.md#overload-with-431-devices-on-azure--2026-12-29),
where the owner's own Devices probably fell silent because they got their audio through
overloaded Azure Devices.

HyParView alone does not give this. It replaces neighbours that are gone; an overloaded
Device still answers now and then and keeps its place. What is needed on top, whatever
neighbour policy is used:

1. **Observe neighbour health.** [Swarm](SWARM.md#neighbour-health) measures
   contact age and direct protocol replies and timeouts. Audio owns late or
   missing frames. Routing uses fresh evidence as a preference. `ba_rating` already tells the
   neighbours how busy a Device says it is. A
   stuck Device may not report itself, so measuring comes first and the rating is a hint.
2. **Say no early. Implemented locally.** [Admission under load](SWARM.md#admission-under-load)
   protects existing slots and return paths. Verify playback under real load.
3. **Tested on Azure** (owner, 2026-12-30): [per-peer setup backoff](SWARM.md#failed-link-setup)
   and staggered Azure lab restarts work. No recovery or setup rates recorded.
4. **Implemented locally.** [Per-neighbour limits](SWARM.md#per-neighbour-limits)
   on direct datagrams, queued work and requests. Check legitimate large
   report bursts and playback under load before adopting the initial rates.
5. **[Adaptive routing](SWARM.md#adaptive-routing) implemented locally.**
   Use an alternate learned hop for reads and test a preferred audio standby
   before switching. Physical neighbour replacement remains open. A busy peer
   may be the only bridge. Verify continuity under local impairment in phase 3.

Done when some Devices in a local Session are slowed down or flooded and the rest keep
playing without a gap.

### Keep the alternatives comparable

Keep overload protection and adaptive routing independent of the link backend.
Repeat the same impairment scenarios with the current neighbour policy and
experimental spare exchange. A fuller HyParView policy remains open.
Resume 5d–g with Iroh, broadcast comparison and topic costs, changing one
component at a time. Keep the existing implementation as control.

## Regions (design, not started)

Owner's definitions, 2027-01-02:

- **Region:** a named closed surface in 3D. Geometry only: no members, no sync.
- **Selection:** speakers and microphones, each a Device and a channel, picked
  by region or property. Parts have positions; a Device only manages them.
- Devices that work together do so in a [Session](#cheap-sessions-manager-built).

Every position is an estimate: value, source (hand or calibration), grade
(good, rough, doubtful) and time. Locked only means calibration leaves it. A
frame is anchored to latitude, longitude and true north, set once and
changeable. The listening position follows the speakers, 1 m high, facing
south by default. A big jump from a good position is an error.

### Problems found, and the simple answer

- No Device knows every speaker, so an asker cannot list a region. A command
  names the region and travels; each Device tests its own parts.
- One Session can span many places. A frame belongs to a place, not the Session.
  Two frames merge only when a calibration hears both.
- Gossiped latitude and longitude tell the whole Session where someone lives.
  Positions travel as metres in a frame; its anchor only if the user sets it.
- Calibration gives a shape, free to shift, turn and mirror. Fit each result to
  the earlier good and locked positions: three not in a line settle it. Members
  fit from the same shared data, and each writes only its own parts.
- A part near an edge would flicker in and out. It leaves only when outside by
  more than its uncertainty. An unlocated part is in no region.
- A carried phone leaves a stale position: age lowers the grade.
- A region ignores walls: who hears whom is measured, not drawn.

Steps:

1. Positions carry frame, source, grade and time.
2. A new calibration keeps the frame: fit to good and locked positions.
3. Regions (a floor outline with bottom and top) and selection; draw them in
   the Speaker layout.
4. A command addressed to a region, with each Device's usual permission.

## Cheap Sessions (manager built)

A job Session has a **system** invitation (owner, 2027-01-02): shown to nobody,
with its expiry (at most 30 minutes) part of the Session ID, and accepted only
from a job invitation. Ordinary links are unchanged and never expire. A
**temporary** kind, visible and expiring, waits until a UI offers it.

**Principle (owner, 2027-01-02): setting up a swarm (Session) should be as cheap
and easy as spawning an Erlang process.** Work shared among Devices gets a
Session of its own, with the admission, neighbours, gossip and cleanup that
already exist. There is no separate idea of a group or a proxy.

A **job Session**:

- is created by a session manager, which invites through the asker's Session,
  counts who joined and stops inviting at the target;
- holds its objective as one synced record, which each member works from;
- shares records between all members, as a Session setting says;
- has a lease: when the asker stops renewing it, members leave. Closing kicks
  as well, but does not depend on it;
- is never shown in the Session list or saved, and what a Device stored under
  its ID goes with it;
- plays no audio. Recordings are not synced through gossip.

The asker is a member and reads its own copy, so it needs no read port.

### Light join and clean end (agreed 2027-01-02, join and end built)

Terms: a job is a **swarm**, not a Session ([swarms and Sessions](SESSIONS.md)).

- Available and working Devices join; a struggling one stays silent, and the
  asker invites another after about a second.
- A job has only its raw ID, never a name, and an ID is never reused.
- The invitation goes to the chosen Devices only, not through the whole parent
  Session, and connections are made through the parent, without Reception.
- A job Session is bare: links, gossip and a work supervisor. No audio or chat.
- A job Session runs no clock of its own; it uses the parent Session's, so it
  cannot disturb it.
- The work is one record a joiner receives first. Each worker picks its share
  from its ID. Work items name task types the Device already has, never code.
- One supervisor and one temporary folder per job hold everything it makes.
  Ending the job removes both, and at start a Device deletes the folder of any
  job that is over.
- Measure messages and time per join before and after each change.

Known gaps in the built manager: it names every job "Job"; invitations are
gossiped Session-wide; load is not checked; a job Session starts everything an
ordinary one does, its clock and audio workers included.

Built 2027-01-02: a job's files are in one marked folder, removed when it closes
and, after a restart, before anything is resumed. Measured then, on silent
Devices on one Mac with a job of 6 in a Session of 21: linked in 1.3-2.8 s, and
joining sends about 1,300-1,400 gossip envelopes, 600-620 KB, above the quiet
Session. Ending sends about 30-70.

Built the same day, the quiet join: a job has no name, each chosen Device is
invited directly (a silent one is told once more and another asked), link setups
travel through the parent, and the job runs no audio, clock or chat and is not
advertised at Reception. Same measurement, three jobs: linked in 2.8-4.6 s,
joining about 760-870 envelopes, 380-440 KB, ending 30-45. Three more jobs on the
final code: every member had its first neighbour, and could work, in 1.3-2.9 s;
all were linked to all in 2.3-15 s, and joining sent 530-1,170 envelopes. So
usually lighter than before, but it varies a lot, and full linking can be much
slower. Still to do: the job keeps a Reception connection of its own;
the load check is untested; a member contacts all the others at once, and
contacting only the asker never linked them all.

Built next: the asker says the objective (task and settings) in the job, each
member says it is there, and `swarm_jobs:share/3` gives each member its Devices by
hashing. Graph collection is the first task: workers ask their share of the parent
Session's Devices, and the asker fetches the graphs from them when it wants
(`job_graphs`). On real Devices (ThinkPad, two iPhones, Mac):
one job had three of four linked after 19 s, the next all four, the last after
19.5 s, so joining is far slower there than on one machine, cause unknown.

Those runs, and the measurements before them, had a fault: a joining member ran
the whole application runtime in the job, clocks included, since only the asker's
was bare. Fixed, and measured again on one machine, three jobs of 6 in a Session
of 21: first neighbour 1.3-1.7 s, all linked 2.3-4.3 s (before 2.3-15 s), 730-1150
gossip envelopes. Not yet run on real Devices.

### Joining a job Session (owner, 2027-01-02)

A Device joins by contacting a Device already in it, not Reception. The
invitation says either "you are first", or lists members to contact. The link
setup (ICE offer and answer) travels through the parent Session, which both are
in. A contact that does not answer is skipped for the next. Reception is only a
fallback when none answers; relay credentials still come from the parent
Session's Reception connection.

### Syncing by gossip (owner, 2027-01-02)

A job Session is small, so its members may know and reach each other and hold
identical copies of everything, synced by ordinary gossip: no custom sharing
among workers. Large graph data is split into record-sized pieces; recordings
stay out. Workers still have to collect from the Devices outside the job, so
the collection code does not all go.

### Recording transfer (owner, 2027-01-02)

Gossip carries the pointer, native code carries the audio. A record in the job
Session names a recording: ID, size, format, checksum and who holds it. A asks
a holder for X, their audio engines connect directly, and A pulls numbered
pieces, asking again for missing ones and resuming from any holder. After the
checksum matches, A is a holder too.

Pulled, not streamed: a live stream may drop packets, which spoils a
measurement. Audio never passes through Erlang. A Device offers a recording,
which may hold voices, only if its owner allows it. Copies are temporary and go
with the job Session. No way to transfer a finished recording was found in the
engine, so this is new native code on each platform, after the first job works.

Whoever uses a recording sees one reader (owner, 2027-01-02): `open(recording
ID)` and then `read`, the same whether the bytes are in a local file or come in
pieces from another Device.

Names are agreed in advance (owner, 2027-01-02): each step of a calibration's
declared instructions says who records and under which name, for example
`{round}/{step}/{device}-{mic}`, so that anyone can ask for it. A checksum
confirms a fetched copy.

The engine also records the audio packets it sends to a stream, exactly as sent,
under our header with their time on the shared clock, and stamps microphone
recordings the same way, so the two line up. That shows what was sent and when;
when a speaker played it still comes from the microphone.

### First use: graph collection

One global network view: the manager invites about 10% of the Session, at least
one. Each worker asks only the Devices whose ID hashes to its number, so nobody
needs a roster. Closing the view closes the job. Keep the current single
collector for comparison; it has coped in the tests so far.

### Work

1. **Measure.** 55 silent Devices in one Session, then a second Session of 6 of
   them: time to form, traffic, memory, and what remains after closing. Check
   that the apps run two live Sessions.
   **First result, 2027-01-02**, three runs of
   [job-session-measure.py](../tests/Swarm/control/job-session-measure.py): 55
   silent Devices in one VM on a Mac, local Reception, job of 6, no code made
   cheaper. All had a link after 0.85-0.88 s and all were linked to each other
   after 1.1-2.6 s; a line reached everyone in 0.4 s; closing took 0.25 s
   (times include about 0.2 s of CLI delay). The VM grew by about 5 MB, not
   returned within 20 s. Tabs closed and parent links stayed. Not measured:
   traffic, what stays on disk, real networks, where ICE setup takes seconds,
   or the apps with two live Sessions.
2. **Make it cheap** where the measurement says: join over the parent Session's
   links without Reception, one link serving several Sessions, a low neighbour
   target, no audio processes, no saved state. Aim: formed in under a second.
3. **Session manager** (built, `swarm_jobs`): create, invite, lease, end and
   forget. A Device accepts from a `grant` holder. Joining still goes through
   Reception. Open: replacing invitees who never come, and stopping an app from
   starting audio workers for a job.
4. **Graph collection** as the first job.
5. **Calibration results** through a job Session. The round still plays on the
   parent Session's clock, which its positions and offsets belong to.
6. **Remove the intermediate group and proxy mechanisms**, once 5 works:
   - group delivery: the `group_promise` kind, `swarm_gossip_group`, the
     `group_have` and `group_want` frames, `swarm_gossip:groups` and its two
     callers in AVOIN;
   - the unbuilt group expressions (`area`, `near`, `union` and the rest) in
     [the target interface](SWARM.md#one-addressing-model), `swarm:region` in
     [DEVICE.md](DEVICE.md#calibration-and-delegated-work), and the proxy
     mentions in [NEIGHBOURHOODS.md](NEIGHBOURHOODS.md) and
     [OVERLAYS.md](OVERLAYS.md).

Kept, because they are not groups of this kind: `swarm_group`'s version check
among neighbours, which calibration uses today (rename it if the name
misleads), and `swarm_remote_groups`, a local nickname for an invitation link.

Open: whether invitations sent as gossip, readable by the whole parent Session,
are acceptable; and how many job Sessions one Device takes part in.

## Audio-regions (stand-in, 2027-01-02, not built)

The owner's model, to implement from until discussed further. It is narrower than
"Regions" above where the two differ: an audio-region is matched by ID, not by
measured hearing.

- An audio-region is Devices that can work acoustically together: at least one
  can play and at least one can record. It has a global ID and optionally a
  readable name; matching uses the ID only.
- Every Session has the default audio-region **all**. A Device with a microphone
  or speaker that meets the other requirements gets it from the Session.
- A Session has at most 200 audio-regions. A Device stores at most 10,000 IDs in
  its own config and reuses them; many Sessions may use one ID.
- The spatial view lists them in a dropdown.
- A calibration job selects its members by audio-region.
- One job Session per audio-region at a time (owner, 2027-01-02). A spatial
  view reuses the region's job if there is one and starts one only when there is
  none; two started at the same moment do no harm. Not built: today each round
  starts its own.

To settle when discussed:

- A reused ID lets unrelated Sessions recognise that a Device has been in the
  same place. Proposed: a Device reveals an ID only to a Session that already
  lists that region.
- A Device carried elsewhere keeps its old regions. Proposed: record when
  calibration last confirmed each membership by sound.
- **all** can be a whole large Session, so a calibration takes a bounded part of
  it and never needs the full list.

## Before the next scale test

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


## Calibration: separate measuring, and a faster sound

Owner's request, 2026-12-28. AVOIN decides; BEAM Audio plays, records and measures. The rounds and
their commands moved to AVOIN the same day.

1. **Done.** Command cleanup.
2. **Done.** Two settings files: `system.device.config` (an app's defaults) and
   `user.device.config`, which holds each output's delay and survives a reinstall.
3. **Done.** `speaker` and `microphone` lists. Location and a microphone's own offset are empty:
   nothing measures them yet.
4. **Done.** `measure output_sync`, `measure clock_sync` and `apply`, for output delays only.
   `calibrate` measures and applies. A delay is still kept per Session: one for every Session needs
   a shared reference. Measuring leaves the music playing (step 5).
5. **Done.** `solfeggio` and `measure output_sync` play a 1 s rising run of solfeggio notes joined by
   glides over the music, the same for every Device, starting 300 ms apart. `calibrate` silences
   the Devices and plays sweeps. `calibrate` and `solfeggio` apply at once.

Not tried with real speakers or rooms yet. If a wired or HDMI speaker turns out to play over
0.25 s late, give outputs that are not onboard the longer slot that Bluetooth has.

## What belongs in which settings file

Owner's rule, 2026-12-28: `system.device.config` is only the default for everything. What a user
or the past made belongs in `user.device.config`: remembered Sessions, bans, and history such as
the last 10 calibration values of a speaker. Checked the same day:

- Already there: settings, saved and open Sessions, and the latest delay of each output.
- Bans: left as they are. The owner has not thought them through yet (2026-12-28).
- **Done.** The last 10 calibration values of each speaker (`speaker_history`).
- Against the rule: builds copy the saved Sessions in the private `device.local.config` into the
  packaged `system.device.config`.

## Next idea: a Session-wide catalog of speaker delays

Owner's request, 2026-12-28: a Device that knows a Bluetooth speaker's delay offers it, and whoever
connects that speaker next starts from a reasonable default before calibrating.

- **What to share.** Not the saved offset: it is relative to the Devices of its round. Share how much
  later the speaker played than the same Device's own speaker in the same round. Only rounds that
  played both give it. The receiver adds it to its own speaker's offset.
- **How to recognise the speaker.** `speaker_id`, a hash of the Bluetooth address. macOS and iOS put
  the address in the output's ID (observed, not promised by Apple). Windows and Android do not give
  it yet: Windows needs the address of the device behind the output, and Android masks it for apps
  without the BLUETOOTH_CONNECT permission.
- **How good it is.** Unknown. The delay also depends on the codec and the phone or computer, so it
  is a default until a round measures it, never a replacement. The last 10 values will show how much
  one speaker varies. Compare one speaker on two Devices before building this.

## Idea: a background service and one audio server

Owner's idea, 2026-12-28. Not started; recent changes are tested in deployment first.

A background process of the OS hosts the BEAM Audio Device (or AVOIN). A second
process runs the audio engine as an audio server. Both sleep when inactive. A
computer then normally has one BEAM VM and one audio server, also with several
Devices in a shared VM. The app window becomes a client of the service.

**Decided (owner, 2026-12-28):** a BEAM VM owns one audio engine; Devices and
Sessions do not. Done: the engine holds one context per Device per Session, and
Devices in a shared VM receive and play the Session. The Azure lab puts up to 21
of them on a VM. Next: measure that on Azure.

Each app has one engine for all its Sessions. Windows has a
[host process](../src/Audio/native/audio_engine/adapters/Windows/process_host.cpp)
that starts on demand and exits after 5 s without use. It only launches the engines,
one per Device, so that capture can exclude them all. On iOS the engine runs
inside the app.

What it could give: audio for many Devices on one computer, one owner of the
hardware and its timing, and [playback that survives an app update](old-stuff/2026-12-27/PLAN.md#os-audio-driver-and-shared-engine).

To settle before building:
- Isolation. One crash would silence every Device on the computer. Separate engines
  were [chosen](DESIGN.md) so that one Device can be updated while another plays.
- How the server keeps apart each Device's keys, streams, volume and capture.
- Which service each OS allows, how it wakes, and who holds the microphone and
  system audio permissions. iOS and Android may not allow a separate process.
- How a new version of the app or service takes over running streams.

A first step could be macOS: one engine process serving two Devices of a shared VM.

## Bridges between Sessions, for 100,000 Devices

Owner's idea and terms, 2026-12-29. The Bridge itself is built and works between local
Devices ([PROGRESS.md](PROGRESS.md)); not yet tried on real ones. It replaces the first
version with a top layer: there is no master Session, only Sessions and Devices that are
in several of them. Bridges can be added or removed at any time. Each Session has its own
invitation and gossip, and may run another implementation of the same protocols.

| Term | Meaning |
|---|---|
| Session | As today. It does not know that others exist |
| Relay | As today: passes audio on inside one Session |
| Bridge | A Device in several Sessions that passes Broadcasts from one to another |
| Broadcast | The audio of one on-air Device, with the same identity and timestamps in every Session |
| Home Session | Where a Broadcast starts; any Session can be one |
| Crossing | One passage of a Broadcast over a Bridge |
| Reach | How far a Broadcast may go: its home Session only, or a number of crossings |
| Constellation | All Sessions connected by Bridges. Nobody owns or lists it |

Agreed with the owner, 2026-12-29:

1. **Bridge is a setting of the Device, off by default.** When on, the Device passes every
   Broadcast whose Reach allows it between all its Sessions, with its speaker on or off.
   Otherwise a phone in a family Session and a public one would send the family's audio
   to strangers, and use up mobile data.
2. **The broadcaster sets the Reach.** By default a Broadcast stays in the Sessions its
   broadcaster is in; going further over Bridges is a choice.

In the owner's words: a Device has several Sessions and has neighbours in all of them. It
does not relay gossip, but it can relay audio through the ordinary stream subscriptions.

How it is built (`ba_stream_bridge.erl`):

3. In each Session a Bridge is an ordinary member on air there, with the usual `on_air`
   right. Its offer's source key names the broadcaster, the crossings made and those left.
4. A Device hears each Broadcast once, from the copy with the fewest crossings. A Bridge
   offers a stream only where no copy is as near, so a ring of Bridges cannot feed itself.
5. The engine session that receives the stream sends it on, encoded and with its original
   timestamps; only the link's setup goes through the other Session. The engine is unchanged.
6. Only Broadcasts cross. Gossip, chat, volume, privileges, kick, ban and microphones do not.

Next: try it on real Devices, then across networks, where the Response time each crossing
needs is still unknown. A Session has its own Response time, so Sessions joined by a Bridge
play together only when theirs are equal.

### Estimate: 1,000 Sessions of 100 Devices, each Bridge in 10 Sessions

Assumes 1.5 Mbit/s per stream (24-bit FLAC music, not measured), so 0.675 GB an hour per
copy; one Broadcast; Azure list prices of 2026-12-29 at the start of a month (traffic
USD 0.08/GB, falling to 0.04; small VM about 0.01 and address 0.005 an hour).

| | 1,000 Bridges, 10 per Session | 300 Bridges, 3 per Session |
|---|---:|---:|
| Crossings to reach every Session (simulated) | 2, rarely 3 | 3 |
| Copies sent by Azure, one per Bridge and Session | 10,000 | 3,000 |
| Traffic from Azure | 15 Gbit/s | 4.5 Gbit/s |
| VMs and addresses, USD an hour | about 15 | about 5 |
| Traffic, USD an hour | about 530 | about 155 |

- Traffic is nearly the whole cost, and it doubles with a second simultaneous Broadcast.
- The members must pass audio on among themselves: about one upload each. If the Bridges fed
  all 100,000 directly it would be 150 Gbit/s and about USD 4,400 for the first hour.
- Three Bridges per Session seem enough: one plays, two are spare.
- Ten memberships on one small VM is plausible, since 18 playing Devices ran on one. A
  relay-only release that never decodes should need less. Neither is measured for Bridges.
- The trial subscription's 36 VMs could, on paper, serve 120 Sessions or 12,000 Devices.

To settle first: the Response time, which must cover every crossing and is the largest
unknown; who decides which Broadcasts a Bridge carries; and how newcomers are given a
Session. A Session that splits can lose its Bridges, so the split must be fixed before this.

**AVOIN Constellation** (owner's idea, 2026-12-29, not started): a separate AVOIN app for
very large audiences, with its own UI logic. It would show Sessions, Bridges and Reach
rather than every Device. The app belongs in the AVOIN repository; Bridges and Reach stay
in the core, so any app or implementation can use them.

Not to be built now. When AVOIN's UI reaches a limit because of Session size, fall back to
this: large Sessions get a dedicated UI, rather than bending the ordinary one to fit them.

Experiment still to do, on one Mac (a ring of 6 Sessions of 3 Devices works): 10 Sessions of 10 Devices and 10 Bridges in a ring, each in two
neighbouring Sessions. Every Session has two Bridges and the farthest is five crossings away.
Go on air in one, measure the Response time each crossing needs, then stop a Bridge. About 4
cores and 2 GB, estimated from 40 playing Devices taking 1.4 cores and 720 MiB.

## Further core work

Keep clock and presentation policy, calibration, stream selection and native
engine work on the audio side. Preserve the [recovery measurements](old-stuff/2026-12-27/PLAN.md#recovery-and-reporting-after-the-25-december-scale-test),
[five-source check](old-stuff/2026-12-27/PLAN.md#five-simultaneous-broadcasts--2026-12-20)
and [transport and platform backlog](old-stuff/2026-12-27/PLAN.md#later--nonblocking-work)
as references. Recheck old assumptions against current code before scheduling them.
