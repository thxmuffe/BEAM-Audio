# OTP process ownership — 2026-12-22

One Device may join several Sessions in the same VM. A process name
identifies a role within its owner. See the [supervision tree](DESIGN.md#71-process-hierarchy-of-one-device).

| Owner | Processes and state | Lifetime |
|---|---|---|
| Device | `ba_settings`, `ba_device_config`, `swarm_saved_sessions`, identity, permission and publication groups, `ba_local_graph`, `ba_stall` | Shared across tabs |
| Device | `ba_reception_sup` and connections by URL, `ba_sessions_sup`, `ba_sessions`, `ba_session_trees_sup` | Closing one tab leaves the others running |
| Device | `ba_audio_device`, native control port or socket, physical I/O | Connection opens with the first Session controller and closes with the last |
| Tab | `ba_session_sup`, `ba_gossip_store`, `ba_reception`, `ba_join` | Exists even for a blank tab |
| Active Session | `ba_session_runtime_sup`, membership, gossip and its lanes (`ba_gossip_lanes_sup`), reads, requests, direct paths, chat, clock, ratings, Response time and playback control | Ends on disconnect or leave |
| Session's local Device | `ba_session_device_sup`, handler, workers, facts and audio observer | Per-Session permissions and local actions |
| Session media | `ba_streams_sup`, `ba_stream_host`, `ba_audio_sup`, `ba_audio_engine`, captures, analysis and calibration | Started on demand within that Session |
| Publication or connection | `ba_audio_source`, `ba_media_session` | Dynamic children identified by PID and attempt |

## Naming and recovery

Device services register locally with OTP. Session callers use
`ba_session_scope:name(Tab, Role)` explicitly at tab boundaries or
`ref(Role)` inside an existing scope. OTP resolves the tuple
`{global,{ba_session,node(),Tab,Role}}` and drops the registration on exit.
The node component separates Devices if distributed Erlang is enabled.
AVOIN networking uses its own Session protocols. The ETS table
`ba_session_registry` still holds scope inheritance, table references and
environment overrides. It does not own process names.

The Device root keeps permission and publication groups before their
dependants under `rest_for_one`. The two children of `ba_sessions_sup`
restart together. A rebuild restores saved Session IDs and discards obsolete
empty tabs. Disconnect on app shutdown targets the open tabs and preserves
return intent.

## Audio ownership

Each Session's stream builder uses the audio payload adapter. Its
`ba_audio_engine` controller owns clock probes, pending replies, stream
listeners and statistics. The Device monitors these controllers and assigns
each a fresh native context. A restarted controller never inherits old events.

The native engine resolves SSRCs and connection IDs inside that context.
It maps one hardware timestamp through each Session clock before summing the
independent mixes. Each microphone subscriber has its own ring and sender.
Hardware correction is shared. `ba_session_alignment` holds and saves the delay
in force, which is added only in that Session's native context.
`ba_session_volume` tells the Session the new volume when a volume key is pressed
on this Device, and the engine the volume that stands.
`ba_calibration_results` owns the
[local Session audio profile](protocols/calibration.md). It asks the optional
[calibration provider](protocols/calibration.md#calibration-provider), which
another application supervises, and never waits for it. It starts last, so its
restart stops no audio. Closing one controller releases only its own
streams and hardware references. See [the control protocol](AUDIO_ENGINE.md#hosting-and-the-control-protocol).

## Findings

### Fixed: audio command, mute-confirmation and diagnostic work

Audio command jobs were monitor-only, mute confirmations were untracked spawns,
and observer diagnostics could outlive their observer. All now use scoped OTP
links and monitors. The trapping owner consumes job results by monitor reference;
normal shutdown explicitly cancels and waits for tracked jobs, while abnormal
owner death propagates through links. Mute completion passes through the original
audio worker instead of a job sending directly to its handler.

Sources: Audio_src/io/ba_audio_worker.erl,
Audio_src/diagnostics/ba_audio_observer.erl,
Swarm_src/base/ba_session_scope.erl.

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

Sources: `Audio_src/engine/ba_audio_engine.erl:init/1`,
`Swarm_src/base/ba_published_state.erl:open/1`,
`Swarm_src/base/ba_local_graph.erl` (the report built from those sections: `Audio_src/streams/ba_device_report.erl:snapshot/0`).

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

Sources: Swarm_src/swarm_device_sup.erl, Swarm_src/bridge/ba_view_stream.erl and
 Swarm_tests/unit/ba_device_recovery_tests.erl.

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

Source: Swarm_src/session/ba_sessions.erl; tests in
 Swarm_tests/unit/ba_device_recovery_tests.erl.

## Ownership that is already clear

- ba_settings/configuration own protected Device-wide ETS; ordinary readers do
  not own or mutate those tables.
- Session runtime uses rest_for_one; significant membership termination closes
  its dependent runtime. Handler precedes its Workers and observer in another
  dependency-ordered branch.
- Media workers monitor their Session controller and stream owners. The Device
  owns the shared transport. Standalone test engines own their private ports.
- Fresh graph collectors own request-local results, distinct from saved Session
  identity/history. No retained Monitor subscription is needed.

All four findings in this review now have local fixes and focused checks.
Active hardware and cross-platform recovery qualification remain separate.
Reuse/module/dependency restructuring remains deferred.
