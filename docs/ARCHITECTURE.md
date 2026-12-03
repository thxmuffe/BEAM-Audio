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

## Architecture principles

- **One default way.** Each behaviour has exactly one implementation. Do not
  add or keep alternative methods, fallbacks, compatibility paths or
  special-case variants; remove them when found. Prefer the standard behaviour
  of OTP and the libraries in use over custom behaviour built on top of them.
  When the primary default behaviour is unclear, ask the owner.

- **Nothing waits (owner 2026-11-29).** Every component sends a request and
  gets its answer some time later; none blocks on another. The UI and the
  BEAM are separate processes talking in messages, and UI components show
  transient (pending) state until the answer arrives. In Erlang a process
  answers from its own state: no `gen_server:call` from inside a callback to
  a process whose latency depends on the network or on another process. Work
  that can be slow (DNS, connects, peer requests) runs in its own process and
  reports back as a message; use casts, monitors and `gen_server:send_request`
  rather than nested calls. Bridges handle requests concurrently and match
  replies by request ID.

- Prioritize established Erlang/OTP patterns, abstractions, libraries, and ecosystem solutions before inventing custom implementations.
- Actively research relevant Erlang solutions rather than defaulting to patterns popular in JavaScript or other ecosystems.



- Prefer architectural simplicity, clarity, and minimal code over feature completeness or defensive complexity.
- Preserve the user’s stated product behavior. Established standards guide implementation mechanics; they do not justify silently adding restrictions or replacing the design with conventional product behavior. Explain proposed departures before implementing them. Easy sharing and playback at the assigned shared time are core requirements.
- Avoid reinventing functionality already provided by OTP or established libraries.
- Erlang/OTP connects, authorizes, configures and supervises the audio pipes;
  audio payloads must stay entirely in native code and OS/media libraries.
  Neither PCM nor encoded audio packets may pass through Erlang processes,
  ports or sockets. Native components own capture, codecs, media transport,
  reordering, buffering, resampling, mixing, metering and playback. Erlang owns
  the shared clock reference, Session presentation policy and correction
  commands; only control/signalling, timing metadata and bounded diagnostic
  summaries cross that boundary. Prefer established native media libraries over
  custom audio engines.
- Build incrementally. Do not introduce features, fallbacks, or complexity for hypothetical future needs.
- Use continuous native audio streams with sample-position timestamps and an
  explicit mapping to the shared Session clock, using established RTP/RTCP
  mechanisms where appropriate. Send an initial mapping promptly and refresh it
  periodically; do not wait for a periodic report to start synchronization.
  This replaces the earlier requirement for an independent absolute timestamp
  on every packet. Arrival order must never define presentation time. Native
  playback follows the agreed Session schedule with smooth rate correction;
  it must not silently select an unrelated adaptive playout timeline. Keep
  software scheduling evidence distinct from physical speaker timing.

## Architecture and repository boundaries

- Keep Session networking, negotiation, trust and runtime control in the BEAM layer. Approved audio backends may execute media transport under Erlang control. UI layers submit commands and display state; keep ordinary text editing, selection, copy and paste simple and available.
- Keep Reception a small, stable authentication, introduction and opaque-message
  routing service. It must not interpret ownership, roles, invitations, audio
  policy or application payloads. Its authentication domain and versioned wire
  fields are fixed transport contracts; ordinary client features and terminology
  changes must not require a Reception update.
- Display errors in native selectable text controls with built-in selection,
  Select All and Copy. Do not render error messages solely as static labels or
  implement custom clipboard/context-menu handling for them.
- Use OTP for process lifecycle, supervision, messaging, links/monitors and process-group membership. Keep admission permission distinct from observed connection/process liveness.
- Keep Session state [event-driven](ARCHITECTURE.md#session-state-changes-are-event-driven).
  The gossip river carries changes, not heartbeats. Silence is normal, not a
  reason to poll peers, refresh presence, or query Reception. React to real
  changes; use one-shot deadlines for actual pending work. A link failure
  is not a Leave. Keep transport checks separate and scoped to relevant
  peers and active streams. Full Session diagnostics must be explicitly
  requested observer work, not a background dependency of ordinary Devices.
- Do not give mutually untrusted Session devices Distributed Erlang connectivity or the ability to invoke arbitrary remote functions. Keep supervision local and cross-device operations authenticated, allowlisted and scoped to explicit permissions.
- `src/` holds only the Device runtime's Erlang (ba_device, built from the root
  `rebar.config`), lower case and grouped by part of the system
  ([docs/CODE_LAYOUT.md](CODE_LAYOUT.md)): `audio/`, `network/`,
  `device/`, `bridge/`, `cli/`, `webapp/` (its own rebar3 project, built into
  `builds/webapp`), plus `styles/`. Components with their own build sit at the
  top: `native/audio_engine/` (C++) and `services/reception/` (mix). Product apps live in OpenSound's
  `src/Apps/`. Unit tests are in `test/`, cross-component checks in `tests/`,
  documentation in `docs/` and repository-wide tooling in `scripts/`.
- Keep the Erlang audio parts (`src/audio/`) platform independent. Platform
  audio bindings and native helpers belong under
  `native/audio_engine/platforms/<platform>/`. Adapters supply source-format descriptions,
  timing metadata and bounded summaries, never audio sample blocks or encoded
  media payloads. Shared Erlang code owns publication metadata, presentation
  policy and backend lifecycle; native components carry and process the audio
  directly. This boundary preserves heterogeneous source formats rather than
  imposing one rate or precision.
- Generated apps, dependencies, runtimes and caches belong under the ignored top-level `builds/` directory. Modify project sources rather than generated copies or downloaded dependency files.
- Keep experimental implementations isolated until the planned integration step. Follow the current accepted plan in [docs/PLAN.md](PLAN.md); do not turn speculative future requirements into present architecture.

## Product and repository split

Use **Session** for logical, mutually untrusted device collaboration,
**Reception** for public admission/introductions, and **Response time** for the
shared playback delay in new user-facing design.
Keep computing capacity literal. **BEAM Audio** is the open-source
technology; **OpenSound App** names only the commercial user interface. Use the
canonical component terminology in TERMINOLOGY.md. Core-owned Erlang modules,
registered processes and native exports use the `ba_` prefix; the OTP application
is `ba_device`, its entry point is `beamaudio`, and configuration uses `BA_*`. A
Subscription is persistent intent; a Media Session is a temporary transport.
Use Session Clock and Playback Offset consistently. Legacy "cluster" names describe
only explicitly trusted Distributed Erlang code, never the secure Session boundary.
Preserve device identity storage, established invitation schemes and signed/wire
protocol constants unless an explicit migration changes them. See docs/NAMING.md
and the accepted roadmap in PLAN.md.

BEAM Audio owns reusable runtime, audio handlers, platform bindings, services,
tooling, tests and project documentation. Commercial UI/app sources live in the
sibling OpenSound repository. Use docs/PLAN.md and docs/PROGRESS.md here for
shared status. App packaging may consume this checkout through BEAM_AUDIO_ROOT;
keep generated core artifacts under this repository's builds/.
Canonical shared PNG/SVG logo artwork belongs in `src/styles/`. OpenSound keeps
its commercial product name while using the BEAM-Audio logo and, where space
permits, “Powered by BEAM-Audio”; platform icon copies are derived from this art.
