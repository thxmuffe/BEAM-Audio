# Current architecture

BEAM Audio owns reusable control, audio processing, native adapters, services and
DSP code. OpenSound owns commercial UI and packaging. Core builds independently.

## Shared Device model

CLI, Inspector and web UI submit commands to the shared Device API. DeviceWeb
and the CLI route Session commands through `ba_sessions`; Device configuration
and persistent settings belong to the backend, not each client. Clients attached
to the same running Device share that memory. An explicitly created observer is
another ordinary Device with its own identity and memory.

Control and rights requests use one pipeline: authenticate, authorize, approve,
execute. Every per-kind rule of a Session request (the rights to ask, how old
it may be, the one module that executes it) is in `ba_requests`, and
every authorized request reaches its executor through `ba_requests:execute/3`.
`ba_requests` delegates all approval decisions to the serialized
`ba_device_config` owner. Rights requests currently wait on the signed Session
board; resource requests wait in Device configuration. Local execution tokens
enforce approved resource use.

**Audio stream control** is Erlang's configuration and supervision of native
streams. Native code owns capture, codecs, media transport and playback.

Use local OTP supervision, messaging, monitors and process groups. Cross-device
operations use authenticated, scoped Session messages. Reception authenticates
connections and routes opaque envelopes. The invitation is the boundary: a
join certificate proves admission. Privileges (`grant`, `on_air`,
`kick_everyone`) are conventions each Device promises and nobody verifies
(PLAN 4d). Saved Device identity and privileges survive ordinary Leave and
shutdown. See [Session admission and policy](SESSION_MEMBERSHIP.md).

## Session gossip: the river

A Device injects a new signed Session record into the river once. Every
Device that accepts a newer record forwards that same signed record over
UDP over every connected direct path, skipping the incoming neighbour. Paths
are two-way: a Device's own active view (up to eight) plus the Devices that
chose it, so a Device that joined after every view was full still hears.
No digest, summary, acknowledgment, network retry or history pull. The
latest local revision doubles as the duplicate filter. Publishing audio
gives a Device no different forwarding role.

When a direct path newly connects, each side greets the other once with
every record it keeps that is still in force; the receiver keeps the newer
ones and forwards them by the same rule. Nobody asks for anything: a record
reaches a Device that joined, restarted or was not yet connected as soon as
it has a path. A connected neighbour graph is necessary, not a guarantee
against UDP loss. ICE setup may use Reception to establish paths; the river
itself never uses Reception, including when a path fails.

Communication is one way: nothing waits for a reply. Requests are records
everyone keeps: a Device wishes for a privilege or a Session setting
(`wish:<what>`), a `grant` holder answers about that Device
(`privilege:<name>`) or writes the setting, a kick names its Device (`kick`,
`kick_everyone`), playback control is `playback_step` and
`playback_result`. Only the Device a record is about acts on it; every
Device shows the same state. Only three things are addressed to one Device:
ICE path setup, stream setup between a listener and a publisher, and reads
of one Device's private state (Inspect). Session authentication and Device
consent still apply. The gossip wire format changes with these topics;
update Devices together.

### Session state changes are event-driven

The river carries actual changes, not periodic liveness messages. A Session
can go five hours without gossip while everyone keeps listening. Silence
alone is not evidence that a Device left, and must not trigger polling,
presence refreshes, or Reception lookups.

React to join and Leave, new records, and explicit local link-up/down events.
A failed link means that path failed, not that the remote Device left the
Session. Keep transport-level connectivity checks separate from Session
presence. Use one-shot timers only for work with a real deadline, such as a
pending request expiring. This is the design rule; the legacy Session tick
has not yet been removed.

Each Device derives its own UTC mapping. Erlang owns Session presentation
policy and stream lifecycle. Native code uses sample-position timestamps to
schedule playback and owns FLAC, SRTP, buffering and output. Only control,
signalling, timing metadata and bounded diagnostics cross the BEAM boundary.
See [Session time](SESSION_TIME.md), the [audio engine](AUDIO_ENGINE.md) and
[Session streams](SESSION_STREAMS.md).

Routine work targets relevant peers and active streams. A CLI Inspector can
explicitly collect wider Session diagnostics. Relaying across neighbours at
large Session sizes remains planned work. Swift hosts keep OS permission and
identity handling and reuse the web UI and the shared BEAM APIs.

## Parallel local Sessions

`ba_sessions` owns the tabs; there is always at least one, and every Session,
the CLI's included, runs in its own `ba_session_sup` OTP tree; `ba_session_scope` resolves local worker names, ETS tables and saved
state under `sessions/<SessionId>/`. OTP ancestor metadata supplies the scope
to supervised children; explicitly spawned helpers inherit it. Scoped names
are `{Scope,Name}` in one local Elixir `Registry` (`ba_registry`, started by
`ba_sup`); Distributed Erlang is not enabled.

Identity and Session memory belong to the Device. `ba_reception_sup` shares one
`ba_reception_connection` connection per URL, dispatching mailboxes to the owning Session and
combining presence watches. Closing a Session detaches only its mailboxes and
sends a scoped signed offline announcement. It never closes another Session’s
connection or revokes ownership. The web shell keeps independent same-origin
Session documents alive; UI navigation does not own audio process lifetime.

## Device consent (implementation in progress)

Permission settings belong to one Device-owned `ba_device_config`, not Session
supervision trees. Every Session resolves that shared owner. Session broadcast
intent stays in its own `ba_join` process. Session leave/rejoin has no authority
to copy or grant Device permissions. The current-profile permission owner starts
with all grants OFF and refuses history changes that would grant a permission.
Final resource enforcement and acknowledged revocation are planned, not complete;
see PLAN.md and the latest security entry in PROGRESS.md.
