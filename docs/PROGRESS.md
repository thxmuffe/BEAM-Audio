# Current implementation and validation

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
