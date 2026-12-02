## Repository workflow — main branch only

This is a small personal project worked on directly by the owner and assistant. Use common sense and favor practical progress over corporate/team rituals, elaborate approval flows, or mechanically applying generic best practices. Make focused edits directly on `main` without creating branches or pull requests unless explicitly asked. Commit and push completed, requested repository changes to `main` by default; do not hand them back as a patch unless asked or blocked from publishing. Do not be excessively cautious about ordinary development breakage: it is acceptable for work in progress to break, and we will fix problems as we find them. Do not knowingly compromise credentials, security boundaries or user data; preserve unrelated changes.

## Test levels

There are two levels of tests, both registered in `scripts/run-tests.py`:

- **Automatic:** unit tests (EUnit, ExUnit, Swift, Node), smoke and
  integration checks. `python3 scripts/run-tests.py` runs them.
- **Regression:** Session load at 16, 100 and 1000 Devices
  (`tests/control/session-load.py`). `python3 scripts/run-tests.py --all`
  runs both levels.

When the owner says "run all tests", run `--all`, regression included. In
ordinary development, choose the tests the change needs. A load size this
host cannot hold reports UNAVAILABLE, which never counts as passed.

## Start with the CLI for Session diagnostics

The public CLI can join an existing Session from its invitation and inspect its
Devices from a terminal; no product UI is required. Read
[CLI usage](src/cli/README.md) before writing a custom probe or driving an
app to investigate runtime/audio behavior. Use the public CLI for high-level
regression tests where it exposes the required operation.

From this repository:

```sh
scripts/cli/beamaudio monitor --all --metrics --invitation-file /private/path/session-link.txt --once --json
scripts/cli/beamaudio inspect device --devicename DEVICE_NAME
scripts/cli/beamaudio monitor --all --devicename DEVICE_NAME --metrics
scripts/cli/beamaudio get methods
scripts/cli/beamaudio call device --devicename DEVICE_NAME --request '{"method":"snapshot"}'
```

The invitation-file form joins an independent audio-disabled observer; omit
`--once --json` for a live terminal display. It works with a valid invitation
for the target Session, including across machines; a Session ID alone grants
no access. `--devicename` instead attaches to an existing local Device. Build
the core if needed; native audio helpers are unnecessary for observation.

`call device` forwards any declared public Device command as JSON through the
same Session router and API as the apps. Omit `--request` to read one object
from stdin (including redirected files). Pass `session` to target a scope and
preserve API fields/types; the Device validates arguments and privileges. New
public API commands need no individual CLI wrapper. Use this path for control
and regression tests before adding bespoke switches or internal probes. It does
not expose arbitrary Erlang module/function calls.

For an agent-created observer, use a private invitation file and a separate
temporary `BA_CLI_HOME`, keep audio OFF, and retain the visible **Inspector Mac**
(or Inspector + platform) label. Inspectors are ordinary Devices, with no extra
privileges; their name must distinguish them from the user's app. At completion,
stop only the observer you created (`stop device --devicename ba-monitor-SESSION_ID`)
unless the user requests continued monitoring. Do not stop the user's Devices.
Compare fresh counter samples and meter age/stage; moving meters or counters
alone do not prove audible playback or physical speaker timing. Keep invitations
and identity seeds out of logs, reports and commits. Visual/listening acceptance
remains user-led.

## Session replaces Buffee — 2026-11-20

**Session** is the name of the concept in UI, documentation, wire protocol and code.
The Buffee/buffet analogy is fully retired. All `buffee` identifiers (modules,
wire fields, signed domains, saved-state files, CLI flags, APIs) have been renamed
to `session`. Do not introduce new Buffee names. Where "session" could also mean
the control protocol's authenticated link or a Media Session, qualify it (e.g.
"link" for authenticated device-to-device relationships, "media" for native media workers).

## Privileges replace roles — 2026-11-15

There are no roles. Everyone in a Session is a Device, and Devices hold
privileges: `grant` (give and take back privileges), `on_air` (send sound to the
Session) and `kick_everyone` (kick one Device or everyone; anyone may rejoin
with the permanent invitation link, so nothing is ended or destroyed). Privileges are requested and a `grant` holder
answers; creating a Session gives the creator all three. Chef, Guest and Owner
are retired words: do not add them to new code, documentation or UI. On the
wire a privilege is its name (2026-11-29). End, Destroy and moderator are retired
words for kicking (2026-11-28); see docs/TERMINOLOGY.md. Session
privileges never answer Device consent; only a Device's own user does. This
supersedes every rule below that speaks of Owner, Chef or Guest roles; read
"Owner" there as a `grant` holder and "Chef" as a Device holding `on_air`. See
docs/TERMINOLOGY.md.

# Repository Instructions

These instructions apply throughout this repository. Keep shared design
principles, development style, architecture and working practices here. Add a
nested `AGENTS.md` only for instructions specific to that subtree; do not repeat
the repository-wide guidance. Dependency-supplied instructions under generated
build directories belong to those dependencies and must not be moved or edited
to reorganize this project's instructions.

Personal preferences supplied by the coding environment apply alongside this
file, including communication style, incremental work, proportionate testing,
live-system approvals and dry-run follow-through. Keep those
preferences in the global instructions rather than duplicating them here.
Dependency instructions apply only within their own dependency subtree; their
build/test requirements do not govern this project's source code.

### Erlang/OTP Architecture Principles

Act as an experienced **Erlang/OTP architect**, not merely a coding assistant.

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
- Challenge my technical assumptions and proposed solutions when more elegant approaches exist.
- Take responsibility for technical recommendations. Explain your reasoning instead of asking me to make decisions requiring expertise I may not have.
- Ask me about product vision, requirements, and desired behavior—not implementation details you should be able to resolve.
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
  custom audio engines. The current Erlang media path is legacy implementation
  to replace, not the architecture to extend.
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

**Guiding principle:** I provide the vision. You provide the technical expertise. Our goal is the simplest elegant architecture that fulfills the vision, not merely code that works.

### Development Style and Working Practices

- Prioritize tokens and effort for design and implementation. Skip optional deployments to iOS or other targets, and builds unless explicitly requested or needed for agreed testing. Pushing repository changes to `main` does not authorize deployment. The user is happy to handle routine mouse clicks and manual steps; give concise instructions when useful rather than automating every action.
- Explain the architectural reason for a change and distinguish implementation, compilation, testing and deployment. Distinguish confirmed facts from assumptions; use primary documentation and existing project code for technical research.
- Preserve unrelated work and respect the requested platform/component scope. Prefer small, reviewable changes over broad restructuring or naming cleanup.
- Keep the current work and next steps in [docs/PLAN.md](docs/PLAN.md), completed work and validation limits in [docs/PROGRESS.md](docs/PROGRESS.md), and usage details in the relevant component README. Keep these instructions focused on enduring principles rather than task status.
- Document incomplete behavior plainly. Do not treat a compiled prototype as a proven connection or a deployed feature.

### Architecture and Repository Boundaries

- Keep cluster networking, negotiation, trust and runtime control in the BEAM layer. Approved audio backends may execute media transport under Erlang control. UI layers submit commands and display state; keep ordinary text editing, selection, copy and paste simple and available.
- Keep Reception a small, stable authentication, introduction and opaque-message
  routing service. It must not interpret ownership, roles, invitations, audio
  policy or application payloads. Its authentication domain and versioned wire
  fields are fixed transport contracts; ordinary client features and terminology
  changes must not require a Reception update.
- Display errors in native selectable text controls with built-in selection,
  Select All and Copy. Do not render error messages solely as static labels or
  implement custom clipboard/context-menu handling for them.
- Use OTP for process lifecycle, supervision, messaging, links/monitors and process-group membership. Keep admission permission distinct from observed connection/process liveness.
- Device requests share one request/approval pipeline. The Device responsible
  for the requested action verifies the requester and applicable permissions,
  makes an explicit manual or automatic approval decision, then executes only
  approved work. Automatic approval does not bypass that stage. Managers use
  the same pipeline and gain no privileges from being Managers. Do not cache
  authentication/authorization verification results: verify request signatures
  and supplied grant/delegation evidence for each request, alongside replay
  protection, current Session policy/revocations and local consent. Persisting
  signed policy and revocation state is distinct from caching a successful
  verification. Avoid separate per-feature authorization paths or routing matrices.
- Keep Session state [event-driven](docs/ARCHITECTURE.md#session-state-changes-are-event-driven).
  The gossip river carries changes, not heartbeats. Silence is normal, not a
  reason to poll peers, refresh presence, or query Reception. React to real
  changes; use one-shot deadlines for actual pending work. A link failure
  is not a Leave. Keep transport checks separate and scoped to relevant
  peers and active streams. Full Session diagnostics must be explicitly
  requested observer work, not a background dependency of ordinary Devices.
- Do not give mutually untrusted Session devices Distributed Erlang connectivity or the ability to invoke arbitrary remote functions. Keep supervision local and cross-device operations authenticated, allowlisted and scoped to explicit permissions.
- `src/` holds only the Device runtime's Erlang (ba_core, built from the root
  `rebar.config`), lower case and grouped by part of the system
  ([docs/CODE_LAYOUT.md](docs/CODE_LAYOUT.md)): `audio/`, `network/`,
  `device/`, `bridge/`, `cli/`, plus `styles/`. Components with their own
  build sit at the top: `native/audio_engine/` (C++), `apps/device_web/`
  (rebar3) and `services/reception/` (mix). Product apps live in OpenSound's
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
- Keep experimental implementations isolated until the planned integration step. Follow the current accepted plan in [docs/PLAN.md](docs/PLAN.md); do not turn speculative future requirements into present architecture.

### Repository split

Use **Session** for logical, mutually untrusted device collaboration,
**Reception** for public admission/introductions, and **Response time** for the
shared playback delay in new user-facing design. Manager and Inspector are predefined processes whose VM placement grants no ownership or override of local consent.
Keep computing capacity literal. **BEAM Audio** is the open-source
technology; **OpenSound App** names only the commercial user interface. Use the
canonical component terminology in docs/TERMINOLOGY.md. Core-owned Erlang modules,
registered processes and native exports use the `ba_` prefix; the OTP application
is `ba_core`, its facade is `ba_runtime`, and configuration uses `BA_*`. A
Subscription is persistent intent; a Media Session is a temporary transport.
Use Session Clock and Playback Offset consistently. Legacy "cluster" names describe
only explicitly trusted Distributed Erlang code, never the secure Session boundary.
Preserve device identity storage, established invitation schemes and signed/wire
protocol constants unless an explicit migration changes them. See docs/NAMING.md
and the accepted roadmap in docs/PLAN.md.

BEAM Audio owns reusable runtime, audio handlers, platform bindings, services,
tooling, tests and project documentation. Commercial UI/app sources live in the
sibling OpenSound repository. Use docs/PLAN.md and docs/PROGRESS.md here for
shared status. App packaging may consume this checkout through BEAM_AUDIO_ROOT;
keep generated core artifacts under this repository's builds/.
Canonical shared PNG/SVG logo artwork belongs in `src/styles/`. OpenSound keeps
its commercial product name while using the BEAM-Audio logo and, where space
permits, “Powered by BEAM-Audio”; platform icon copies are derived from this art.

Device is the entity; privileges determine participation. Manager is a
separate coordination responsibility; Worker is a local process. Keep Device
in entity labels, lists and counts, and display privilege information separately.

**Buffee** is a retired name for a Session. Do not introduce or restore it.

## Trusted grant holders and return

The invitation link is the boundary (PLAN 4d, 2026-11-29). Privileges are
conventions: a Device promises the privileges it holds, and nobody verifies
that promise. A `grant` holder may give and take back privileges, including
`grant` itself, and kick a Device. Kicking everyone needs `kick_everyone`. A
kick asks a Device to leave; it may rejoin with the link. Leave and
disconnection preserve privileges, including full shutdown; Kick everyone is
separate. Do not add speculative offline ceremonies, quorums or an external
registry. Manager/Inspector placement grants no privileges.
