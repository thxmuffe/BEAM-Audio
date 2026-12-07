# OTP ownership review — 2026-12-07

Scope: shared Device/Session supervisors, scoped names and ETS publications,
configuration/process groups, native engine and asynchronous Session work.
This is a focused source review with isolated reproductions, not a full fault-
injection audit. Standalone engine publication ownership is now fixed below;
Registry/pg restart policy and Session helper lifetimes remain unchanged.

## Findings

### High: Registry restart can leave trapping owners alive but unnamed

`ba_device_sup` puts ba_registry before its dependants under `one_for_one`.
`ba_session_scope` uses that Registry for scoped names. Registry registration
links the registrant to a Registry worker: non-trapping owners can die when
it stops, while trapping owners can survive with their registrations lost.
`ba_audio_engine` and ba_chat trap exits; their catch-all handlers do not
restore registration when a Registry worker exits. The root does not order a
coherent restart of all dependent Session trees after Registry replacement.

An isolated Registry test confirmed a trapping registrant stayed alive while
lookup returned [] after stop/restart. The earlier non-trapping check exited on
shutdown, so this is not a claim that every registered process survives.
Full application/native cleanup after this failure remains untested.

Recommendation: define one dependency failure domain for Registry and its
Session users, or explicitly recover registrations. Do not blanket-change the
root strategy without accounting for dynamic Session children and native stops.

Sources: `src/ba_device_sup.erl`, `src/network/invitation/ba_session_scope.erl`,
`src/audio/engine/ba_audio_engine.erl`, `src/network/gossip/ba_chat.erl`.

### Fixed: standalone engines shared one named ETS publication

`ba_audio_engine:start_link/1` permits multiple unnamed standalone engines.
Each init opens ba_audio_connection_stats through ba_published_state. Without
Session scope, ba_session_scope:new_table creates the same named ETS table.
The second live owner gets badarg from ets:new. Scoped production engines use
separate table IDs, so the demonstrated collision is the unscoped path.

An isolated two-owner publication test reproduced badarg. It did not launch
native engines. This matches the ownership mechanism behind the earlier
standalone test failure; it is not evidence that all engine crashes share it.

Fixed by using the existing standalone owner/event channel for connection
snapshots. Only the normal Session engine opens/publishes the scoped ETS view.
No new registry, global name or statistics API was introduced.

Sources: `src/audio/engine/ba_audio_engine.erl:init/1`,
`src/device/ba_published_state.erl:open/1`,
`src/network/invitation/ba_session_scope.erl:new_table/2`.

### Medium: Device process-group restart has no matching consumer recovery

The permission and publication pg scopes are independent `one_for_one` children.
Permission executors cache the Registry PID; configuration also records it and
rejects commits after replacement (`permission_registry_lost`). That protects
against silently accepting an old registry, but recovery requires more than
restarting pg. Publication subscribers join their pg once; the current code
has no shared re-subscribe path after that pg restarts.

These are source-confirmed recovery gaps, not a reproduced permission bypass.
Whether existing native streams stop promptly needs a separate fault test.
Recommendation: specify recovery/failure policy for each group's dependants;
keep denial on stale grants, and restore subscriptions or restart their owners.

Sources: `src/ba_device_sup.erl`, `src/device/ba_device_permission.erl`,
`src/device/configuration/ba_device_config.erl`, `src/device/ba_published_state.erl`.

### Medium: asynchronous Session work can outlive its coordinator

ba_sessions tracks new/replace lifecycle helpers with spawn_monitor, but ordinary
request dispatch, close and restore helpers use unlinked spawn. Monitoring
observes a helper; it does not stop that helper when ba_sessions dies. Helpers
can finish against a replacement coordinator or continue operating on a scope
that is being closed. Existing broad catches also hide some lifecycle errors.

This is a source-review risk; no stale completion was reproduced. Recommendation:
make cancellation/generation ownership explicit for Session work and test a
coordinator restart during an outstanding request before choosing a mechanism.

Source: `src/network/invitation/ba_sessions.erl` (restore, close, run, lifecycle).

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

Next implementation recommendation: define the root Registry/pg failure policy
now that standalone engine statistics no longer collide.
Reuse/module/dependency restructuring remains deferred.
