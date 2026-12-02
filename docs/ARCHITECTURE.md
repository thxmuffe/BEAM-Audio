# Current architecture

BEAM Audio owns reusable control, audio processing, native adapters, services and
DSP code. OpenSound owns commercial UI and packaging. Core builds independently.

## Shared Device model

The CLI and web UI submit commands to the shared Device API. DeviceWeb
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
`ban`) are conventions each Device promises and nobody verifies
(PLAN 4d). Saved Device identity and privileges survive ordinary Leave and
shutdown. See [Session admission and policy](SESSION_MEMBERSHIP.md).

## Device-to-Device transport

Session data travels directly between Devices. Gossip uses accepted neighbour
links while a Device participates in the Session. Native media connections
start when a listener subscribes to an on-air source and end with the subscription. Today
the media connection terminates at the publishing Device. A future Device-based
media distribution design can change that endpoint.

Each layer chooses its own direct network path and can try another available
interface, such as cellular on a phone. Reception authenticates Devices,
offers possible contacts and carries bounded ICE setup envelopes for direct
links at join or repair. The target permits only that setup traffic through
Reception. Application messages and media use Device-to-Device paths. When
no such path can be established, the Device stays disconnected or continues
through its other neighbours. See the [current implementation gaps](PLAN.md#direct-transport).

## Session gossip: the river

A Device injects a new signed Session record into the river once. Every
Device that accepts a newer record forwards that same signed record over
UDP to its connected neighbours, skipping the incoming neighbour. Both
Devices choose the link before sending river records on it. The startup
target leaves room for later inbound neighbours. No digest, summary,
acknowledgment, network retry or history pull. The
latest local revision doubles as the duplicate filter. Publishing audio
gives a Device no different forwarding role.

When a direct path newly connects, each side greets the other once with
live river records and its own Device facts, presence, and playback status.
Device records stay between direct neighbours and their live copies are
discarded when the link closes. A Session has no global Device roster. The
receiver keeps newer river records and forwards them by the same rule. A record
reaches a Device that joined, restarted or was not yet connected as soon as
it has a path. A connected neighbour graph is necessary, not a guarantee
against UDP loss. ICE setup may use Reception to establish paths; the river
itself never uses Reception, including when a path fails.

Each topic defines when forwarding stops. A Session-wide record such as a
publication uses `always`: neighbours forward the first copy. A privilege
wish uses `until_handled`: a holder who immediately grants or declines it
sends the answer in its place. An open wish continues while a manual decision
is pending. The answer names the wish revision. Devices that know the answer
omit the answered wish from forwarding and from greetings.

On startup a Device tries saved neighbour IDs and up to eight total contacts.
It uses Reception to get a random sample of mailbox advertisements and
exchange fresh ICE details with a first contact. Recent disconnected contacts
can appear in that sample. A Device that still has zero neighbours can get
one fresh sample during startup. The newcomer asks a contact to forward a
short-lived, signed join promise. A Device that can take the attempt starts
the callback and stops the walk. The callback ICE exchange can return along
the same route. Both first-contact and callback ICE promises use
the same signature and freshness checks, revision history and topic handler.
The envelope carries the temporary return route. Each Device counts only
connected links it has accepted. Startup finishes at the target or after eight
seconds. After losing a neighbour, a Device tries contacts from its last sample
before asking Reception for a fresh one.

Communication is one way: nothing waits for a reply. Requests are records
everyone keeps: a Device wishes for a privilege or a Session setting
(`wish:<what>`), a `grant` holder answers about that Device
(`privilege:<name>`) or writes the setting, a ban names its Device (`ban`),
playback control is `playback_step` and `playback_result`. Only the Device a
record is about acts on it, except a ban, which every Device acts on; every
Device shows the same state. Neighbour decisions, ICE path setup, stream
setup and private reads (Inspect) are sent to one Device. Session
authentication and Device consent still apply. Both delivery scopes use the
same signed record format.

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

Routine work targets relevant peers and active streams. The CLI can
explicitly collect wider Session diagnostics. Relaying across neighbours at
large Session sizes remains planned work. Swift hosts keep OS permission and
identity handling and reuse the web UI and the shared BEAM APIs.

## Parallel local Sessions

`ba_sessions` owns the tabs; there is always at least one, and every Session,
the CLI's included, runs in its own `ba_session_sup` OTP tree; `ba_session_scope` resolves local worker names, ETS tables and saved
state under `sessions/<SessionId>/`. OTP ancestor metadata supplies the scope
to supervised children; explicitly spawned helpers inherit it. Scoped names
are `{Scope,Name}` in one local Elixir `Registry` (`ba_registry`, started by
`ba_device_sup`); Distributed Erlang is not enabled.

```
ba_device (application) → ba_device_sup        the Device
  settings, Device configuration, saved Sessions, Reception connections, ba_sessions
  ba_session_sup, one per Session               Reception mailbox, ba_join
    ba_session_runtime_sup                      membership, gossip, chat, clock
      ba_session_device_sup → ba_session_device_handler, its Workers
```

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

## Design direction: Open Session and BEAM Audio

BEAM Audio currently contains both peer coordination and audio. The long-term
direction is to make the two independently reusable. These are working
boundaries, not a migration plan, repository split, or naming change.

- **Open Session** (working name): a general-purpose, zero-trust peer runtime.
  It introduces Devices, establishes authenticated links, and carries shared
  facts by gossip and addressed messages directly. The invitation can outlive
  a live Session. Admission is not permission to use another Device's
  resources: each Device joins on its own terms and keeps local control over
  what it offers and what it agrees to do. The runtime has no audio concepts.
- **BEAM Audio**: synchronized audio on top of a replaceable signalling
  adapter. It owns clock synchronization, timing observations and playback
  policy, source announcements, and opening and closing stream subscriptions.
  The native media path still carries the samples.
- **OpenSound**: the app suite and tooling that put these pieces together for
  real installations, including setup, calibration and diagnostics.

A small Erlang behaviour owned by BEAM Audio is one possible adapter seam:
watch for and push relevant changes, publish a fact, or send a message to a
peer. Open Session could be the first implementation. The adapter carries
timing, state and subscription messages; it does not interpret them, poll
peers, or block waiting for a remote reply. An audio subscription stays an
audio concept, not a network subscription. No exact callbacks or migration
order are decided. The boundary works if a non-audio app can use Open Session
and BEAM Audio can synchronize speakers on a different Device network.

### Spatial sound on a shared timeline

The audio direction is to describe and distribute sounds according to their
3D position over time, so only relevant audio needs to reach a region and each
speaker can render its part. A sound object describes where and when to render;
it does not prescribe an encoding. A live waveform, a synthesized sound, or
a preloaded clip triggered by a cue can all share the same playback timeline.
Automatically representing recorded audio with compact descriptions is worth
exploring, but is not a prerequisite for spatial audio or a replacement for
the native waveform path.
