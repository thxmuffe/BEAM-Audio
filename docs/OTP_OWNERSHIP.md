# OTP ownership review — 2026-12-07

Scope: shared Device/Session supervisors, scoped names and ETS publications,
configuration/process groups, native engine and asynchronous Session work.
This is a focused source review with isolated reproductions, not a full fault-
injection audit. Standalone engine publication ownership is now fixed below;
Registry/pg recovery and temporary local-work ownership are now fixed below.
These scopes isolate one Device's neighbours/gossip; they are not remote Session entities.

## Findings

### Fixed: audio command, mute-confirmation and diagnostic work

Audio command jobs were monitor-only, mute confirmations were untracked spawns,
and observer diagnostics could outlive their observer. All now use scoped OTP
links and monitors. The trapping owner consumes job results by monitor reference;
normal shutdown explicitly cancels and waits for tracked jobs, while abnormal
owner death propagates through links. Mute completion passes through the original
audio worker instead of a job sending directly to its handler.

Sources: src/audio/io/ba_audio_worker.erl,
src/audio/diagnostics/ba_audio_observer.erl,
src/base/ba_session_scope.erl.

### Fixed: Registry and its users now recover together

The Device root uses rest_for_one in dependency order. A Registry failure
stops dependent owners before recreating their registration/permission scopes.
`ba_registry_watch` monitors the Registry's actual partition owners: replacing
one invalidates registrations even when the Registry supervisor survives.
If the supervisor is hard-killed, the watcher waits for its old partitions to
stop before the root starts a new Registry, preventing name collisions.

Session coordination and dynamic trees now share a one_for_all parent:
ba_sessions_sup owns ba_session_trees_sup and ba_sessions. Recovery replaces
the entire dynamic tree owner, clears ephemeral scope bindings and restores
saved Session IDs. Old empty-tab child specs cannot reappear beside restored
tabs. Device identity and settings stay outside this failure domain.

Validation: fault tests kill the Registry supervisor and a partition, check
that trapping owners stop, restored names resolve and old Session trees/bindings
are gone. A disposable native-engine check confirmed that the owner, port and
OS process exit and a fresh engine starts after both failures. These are local
macOS process checks, not physical audio tests.

Sources: src/ba_device_sup.erl, src/session/membership/ba_registry_watch.erl,
ba_sessions_sup.erl, ba_session_trees_sup.erl and ba_session_scope.erl.

### Fixed: standalone engines shared one named ETS publication

`ba_audio_engine:start_link/1` permits multiple unnamed standalone engines.
Originally each init opened ba_audio_connection_stats through ba_published_state.
Without Session scope this created the same named ETS table; the second live
owner got badarg from ets:new. The demonstrated collision was the unscoped path.

An isolated two-owner publication test reproduced badarg. It did not launch
native engines. This matches the ownership mechanism behind the earlier
standalone test failure; it is not evidence that all engine crashes share it.

Fixed by using the existing standalone owner/event channel for connection
snapshots. Only the normal Session engine publishes these statistics. Published
sections now belong to the single Device-local graph, which monitors publishers;
standalone snapshots continue to use their explicit owner/event channel.

Sources: `src/audio/engine/ba_audio_engine.erl:init/1`,
`src/base/ba_published_state.erl:open/1`,
`src/base/ba_local_graph.erl` (the report built from those sections: `src/streams/ba_connection_map.erl:snapshot/0`).

### Fixed: process groups and their consumers recover together

Permission/publication pg owners precede configuration and Session trees in
the root's rest_for_one order. Their replacement stops old resource owners,
then recreates authority, tokens and Session subscribers. Existing settings
are restored; stale permission generations remain invalid.

Bridge/SSE view streams live outside this tree. They monitor the publication
pg PID, retry attachment only during an outage, rejoin their shared/scoped
groups and refresh current views. Expected shutdown races do not kill the
stream; normal operation adds no polling loop.

Validation: permission/publication pg fault tests verify fresh grants and
membership, invalid old tokens, a surviving stream and real view updates after
recovery. Native owner/port/OS-process teardown and fresh engine startup passed
for both pg faults on macOS. iOS/Windows and active hardware playback recovery
remain untested.

Sources: src/ba_device_sup.erl, src/bridge/ba_view_stream.erl and
 test/ba_device_recovery_tests.erl.

### Fixed: temporary work follows its local Device owner

All request/restore/close/start work in ba_sessions now uses one tracked
linked-and-monitored job path. Links end work on owner crashes; normal shutdown
also kills and waits for pending jobs. Job failures return errors without
crashing the owner. Results are handled from known monitor references inside
that same process; no helper sends a completion to its replacement by name.
Restore requests use the original owner PID, and tree operations capture their
original supervisor PID. Closing work reserves its scope until it finishes;
late ordinary results for a removed/closing scope are rejected.

These are local slow operations, retained to keep Device callbacks responsive.
No separate Session actor, service or lifecycle framework was introduced.

Validation: pending requests die on normal stop and hard kill; a stale result
cannot mutate the replacement owner; a failed job leaves its owner running;
closing a scope rejects its pending result; a blocked tree start is cancelled.
The focused run (including recovery, consent, views and join/restore checks)
passed 23 tests. Already-dispatched operations are not transactions and are not
rolled back; existing supervision still owns the actual neighbour/media workers.

Source: src/session/membership/ba_sessions.erl; tests in
 test/ba_device_recovery_tests.erl.

## Ownership that is already clear

- ba_settings/configuration own protected Device-wide ETS; ordinary readers do
  not own or mutate those tables.
- Session runtime uses rest_for_one; significant membership termination closes
  its dependent runtime. Handler precedes its Workers and observer in another
  dependency-ordered branch.
- Media workers monitor their native engine and stream owners; engine port/socket
  cleanup belongs to ba_audio_engine. This is clearer than transferring media
  ownership to UI windows. It does not prove every hardware shutdown path.
- Fresh graph collectors own request-local results, distinct from saved Session
  identity/history. No retained Monitor subscription is needed.

All four findings in this review now have local fixes and focused checks.
Active hardware and cross-platform recovery qualification remain separate.
Reuse/module/dependency restructuring remains deferred.
