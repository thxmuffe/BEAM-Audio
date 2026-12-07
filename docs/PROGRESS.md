# Current implementation and validation

## One local graph per Device — 2026-12-07

`ba_local_graph` now owns all published sections in one protected ETS table,
replacing the individual owner tables. Existing publication/subscription APIs
use this storage. Session namespaces remain separate within the one Device
process. Publishers are monitored: death clears their sections and a replaced
publisher cannot overwrite or remove its successor's values. Graph failure
restarts dependent publishers through the root's existing rest_for_one order.

The local connection snapshot is maintained on publication/invalidation, with
one-second local refreshes for transport counts, clock readings and meter ages.
Monitor collection reads this ready snapshot and still collects remote reports
fresh for each request. No remote graph cache or periodic network traffic is
introduced; operational transport/clock tables retain their owners.

Validation: 86 focused EUnit checks pass, covering namespace isolation, ready
reads without owner calls, owner death/replacement, subscriptions, standalone
engine events and Device recovery after graph failure. Default compilation and
the three-Device local Monitor integration pass (two collectors, transport
counts, no retained answers, departed Device absent). No 128-Device performance
run, native/product build or deployment.

## Addressed Monitor replies and traffic counts — 2026-12-07

Collection requests still flood; graph/name replies return only to the requester
along the request's first-arrival route. Replies are never retained or broadcast.
The existing bounded request record owns the return route; a broken route means
a missing report this round, with a fresh request needed to retry.

Graphs and Monitor frames now expose cumulative gossip-envelope sent/received
counts, bytes, send errors and a restart timestamp per Device. Graph totals
include their reporting-Device count. Forwarding, duplicates and rejected
received envelopes count; ICE/STUN and native media do not. Sends count transport
handoffs, not delivery acknowledgements; asynchronous snapshots omit their own
subsequent reply sends. Optional session-load/regress-test flags
`--max-gossip-sent` and `--max-gossip-received` assert caps after graph steps,
requiring complete counter coverage. No arbitrary default cap is imposed.

Validation: 74 focused EUnit checks and three Python checks pass; default-profile
compilation and a disposable three-Device integration pass, covering two
independent collectors, transport counts, no retained replies and departed-Device
absence. The 128-Device CPU effect has not been remeasured. All participating
runtimes need this collection schema; no product/native build or deployment was
performed. Bans are unchanged.

## 128-Device startup CPU investigation — 2026-12-07

The owner's run (session-load-9cmr9ht3) started 128 Devices plus a Monitor in
12.6 s. Audio is disabled by default above 100 Devices; saved graphs show zero
streams. The joined check took two collections; settled made 12 in 62.742 s.
Its final graph has all 129 reports, converged neighbours and one direct group
(406 links). Only clock checks failed: 84 Devices report time-server timeouts.

CPU spikes recur roughly every five seconds during settled, matching repeated
fresh graph collections. Each collection separately requests names and graph
blocks; their replies were then river-flooded to all Devices. Assuming one graph
block per responder and the final topology throughout, 256 answers/round can
cause about 175k link sends, or about 2.1M over 12 rounds. These are topology
estimates, not recorded transport counters; earlier rounds/topology vary.
Each envelope is decrypted/decoded; each new record verifies its signature and
join certificate. Exact retained duplicates reuse record verification but still
need envelope processing. Existing gossip trace counts deduplicate accepted
records and do not measure all sends/duplicates. Memory compression also reached
about 10.5 GiB with pressure warning. No CPU profile was captured during that
finished run, so crypto/serialization/GC/OS costs are not apportioned.

These observations motivated the addressed replies above. A new run is needed
to separate remaining observer work from quiet-peer load and attribute CPU costs.

## Temporary local-work ownership — 2026-12-07

The Device's tab/router now owns request, restore, close and start jobs through
one linked/monitored path. Normal shutdown cancels and waits for pending work;
crashes end it by links. Results are applied only by the original owner through
known monitor references, and closed scopes reject late results. Restore/tree
operations retain original owner/supervisor PIDs instead of targeting replacements.
This adds no independent Session entity or new lifecycle framework.

Validation: 23 focused EUnit checks pass, covering owner normal stop/hard kill,
job failure, stale results, closing scopes, cancelled tree starts and existing
recovery/consent/view/join behaviour. Compiled in the test profile; no full
regression, product build, native rebuild or deployment was performed. These
checks do not promise rollback of commands already accepted by another owner.

## Registry and process-group recovery — 2026-12-07

The Device root now restarts dependants in order when Registry/pg owners fail.
A small Registry partition watcher also detects registration loss beneath a
surviving Registry supervisor and waits out orphaned partitions after a hard
kill. Session trees and their coordinator share one_for_all supervision; their
dynamic tree owner is replaced and ephemeral bindings cleared before restoring
saved IDs. Identity/settings remain outside that group. External view streams
monitor/rejoin the publication scope and resume pushed updates.

Validation: nine focused EUnit checks pass, including five injected failures
(Registry supervisor, Registry partition, permission pg, publication pg and
Session coordinator), existing consent/view tests, old-owner stop, clean tree
restoration, stale tokens, fresh permission-group membership and post-recovery
view delivery. A disposable macOS native check passed for all four Registry/pg
faults: old owner/port/OS process stopped and a restored Session started a fresh
engine. Native binary was reused; no microphone, playback or external Session
was used. This does not prove active audio/hardware-buffer draining or iOS/
Windows recovery. No product build/deployment or full regression was run.
Evidence: /tmp/ba-device-recovery-tests.log and
/tmp/ba-native-recovery-check.log. Temporary work ownership is fixed above.

## Standalone engine statistics ownership fixed — 2026-12-07

Standalone engines no longer open the Session's named statistics table. Their
connection snapshots go to their existing explicit owner as ordinary engine
events. The normal Session engine still owns/publishes its scoped ETS view.
No shared publication abstraction or new global registration was added.

Validation: six focused EUnit checks pass (standalone snapshot delivery,
Session statistics publication and existing published-state tests). The core
compiles. The existing two-native-engine loopback ICE regression passes,
connecting in 503 ms despite incomplete STUN gathering; both standalone engines
start concurrently without the ETS collision. No physical audio, full regression,
platform packaging or deployment was performed. Registry/pg and Session helper
ownership findings remain open for the next incremental change.

The owner clarified that Ban is valid live-gossip state checked by peers during
join; Kick is requested Leave, allowing rejoin unless banned. Corrected the docs
that had treated Ban itself as contrary to the design. Source still marks the
ban topic `remember => true` and saves the author's record through ba_gossip_store;
that retention discrepancy is recorded separately, with no Ban behaviour change.

This is the current summary, not the historical work log. Full prior notes,
including validation limits and unselected proposals, are in
[old stuff](old-stuff/2026-12-07/PROGRESS.md). Current design is
[ARCHITECTURE](ARCHITECTURE.md); next work is [PLAN](PLAN.md).

## Documentation and leftover cleanup — 2026-12-07

Archived the accumulated roadmap/history, completed messaging/layout migrations,
speculative future architectures and obsolete consent/backend descriptions.
Shortened architecture, plan, layout, terminology, names and Session policy.
Replaced the obsolete Reception Session/chat description with its actual opaque
transport boundary. Removed retained-Monitor timing claims and stale source links.
The owner confirmed the working directory layout; workspace guidance now matches it.
Archived obsolete product release/catalogue notes and the old Opus/adaptive-
playback build handoff; current release verification stays explicitly incomplete.

Removed the old map-shaped open_sessions adapter; the current writer and reader
use Session-ID binaries. This does not change identities, invitation format,
privilege migration or running Devices. The changed ba_sessions module compiles
with warnings as errors. An isolated init check verified that current IDs
restore while obsolete map entries are ignored, using only in-memory fixtures.
No application deployment or full regression was run.

The [OTP ownership report](OTP_OWNERSHIP.md) covers Registry/pg restart dependency
problems, standalone-engine ETS ownership and asynchronous Session helpers.
Isolated tests reproduced the named ETS collision and a trapping registrant
surviving Registry restart without a registration. Whole-runtime fault recovery
and native shutdown were not exercised; no ownership fix is claimed.

## Recent implemented work awaiting broader validation

- Monitor/graph refreshes collect fresh bounded reports, without retained
  monitor_report history. CLI graph output and regression checks share the graph.
- Neighbour reconnects release active slots and have a setup deadline. Live
  iPhone/Azure validation remains distinct from unit/integration checks.
- Network-change diagnostics explain recorded old/new paths. They did not
  narrow the restart policy; equal logged fields do not prove equal routes.
- Azure supports max-per-VM placement, post-count list/status and CPU/load
  reporting. New resource sampling needs an updated lab release on VMs.
- One shared local resource sampler covers runner suites and direct regression
  runs. Console samples are compact; full readings stay in logs. Thirteen focused
  checks passed before this documentation cleanup; a macOS sampling check ran.
  Linux/Windows resource paths and full application regression were not re-run.

## Design/code gaps

Ban is distinct from Kick and belongs in live gossip. Its author's current
disk retention differs from the clarified design; no Ban or stored privilege
conversion was changed during documentation cleanup or the engine fix.
Hardware timing, uninterrupted playback across the whole test interval and
cross-platform failure recovery are not proven by a graph snapshot or a compile.
