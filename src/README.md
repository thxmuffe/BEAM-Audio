# The Device runtime (ba_core)

The runtime uses local OTP supervision and authenticated scoped messages.
Ordinary Devices never obtain Distributed Erlang connectivity. Devices hold
`grant`, `on_air` and `kick_everyone` privileges, independent of process placement.

Everything under `src/` is lower case and grouped by part of the system. The
Erlang parts are built from the repository's root `rebar.config` (module
names do not depend on folders); their unit tests are in `../test/`.

| Folder | Holds |
| --- | --- |
| `src/` (top) | the Device runtime itself: the application, root supervisor, runtime start |
| `audio/engine/` | owner of the native engine port, ICE configuration |
| `audio/streams/` | the OTP side of audio streams: supervisor, publications and capture, subscriptions, stream setup, stream format |
| `audio/native/` | the C++ engine (`core/`) and its OS audio layers (`platforms/`) |
| `network/communication/` | how messages are formed, sent and received: COSE framing, JSON, wire IDs, direct ICE paths, the link protocol |
| `network/gossip/` | how messages behave: records, rules, anti-entropy, timing, join and leave, chat |
| `network/reception/` | this Device's Reception connections and routing |
| `network/invitation/` | invitation links and one link's namespace: the link, this Device in one Session, Session records, scope, open Sessions, supervisors |
| `network/authentication/` | who wrote a message and whether it holds the link: Device key, invitation key, join certificates, envelope key |
| `device/` | this Device's own resources: handler and audio Worker, label, execution checks, playback control, the UI snapshot |
| `device/configuration/` | what every Device restores at start: settings, checkpoints, consent and request policies, remembered Sessions |
| `device/clock/` | UTC per Device, the monotonic mapping, SNTP, Response time |
| `device/requests/` | how every request is handled: the pipeline, the request board, privileges |
| `device/monitoring/` | every Device can monitor: monitor, audio diagnostics and levels, inspection, counters, crash notices |
| `bridge/` | between the BEAM and the app around it: JSON bridges (Mac stdio, iOS loopback), the Device API, pushed views; `platforms/` the native side (iOS in-process BEAM, identity storage); `web/` DeviceWeb, which serves the web UI to a browser (its own build) |
| `cli/` | the command-line Device: launcher and its Erlang modules (part of ba_core) |
| `reception_service/` | the Reception service deployed on Render (Elixir, its own build) |
| `styles/` | shared logo artwork; shared styles for tooling later |

The layout and the renames still to come are in [CODE_LAYOUT.md](../docs/CODE_LAYOUT.md).

In Automatic, while any unpaused input is published (system capture, microphone or another
source), the Device automatically requests a shared Response time of 2.5 times
the fresh sample-weighted Session delay average. It checks after 0.5 seconds,
then at 1, 2, 4 and finally 5-second intervals. A new input or playback start
resets that cadence. The result rounds to whole milliseconds and is capped at
3000 ms; a 45 ms mean gives 113 ms. Without fresh measurements the setting stays
unchanged. Grant holders sign changes; other members request them through the
authenticated Session request path, including microphone-only publishers.
Passing a numeric `offset_ms` to `offset` pins that delay. Passing `"automatic"`
resumes adjustment from the current value. The mode travels with signed Session
settings. See [timing](../docs/SESSION_TIME.md).

Compile with `rebar3 compile` here. Run repository EUnit checks with `rebar3 eunit`
from this directory; see [builds](../docs/BUILDING.md). Use private persistent `BA_STATE_DIR` and
`BA_IDENTITY_SEED` for a stable Device. Never print or share identity seeds.

`ba_runtime:start()` starts an idle runtime. `ba_join:create/2`,
`join/1`, `leave/0` and `kick_everyone/0` control participation. Membership provides
`request_privilege/1`, `grant_privilege/2`, `take_privilege/2` and invitations. Applications use `ba_device_api`;
frontends submit commands and display snapshots, without owning policy.

`ba_inspection` owns the shared Inspect approval for local/remote capability
reads and bounded log reads, including log validation and the chunk-size limit
used by the Device API and CLI. Plain capabilities remain public within an
authorized Session. `ba_session_control` sends synchronous peer reads through
one helper for transport errors and caller bookkeeping. See the
[CLI usage guide](CLI/README.md#inspect-consent-and-log-downloads).

Contracts and local consent gate Workers independently of admission. Shared
clock targets remain in Erlang; native hosts process and transport audio. Reception provides
connection authentication, live mailbox lookup and bounded opaque routing.

Read [architecture](../docs/ARCHITECTURE.md),
[membership](../docs/SESSION_MEMBERSHIP.md),
[protocol](../docs/SESSION_CONTROL_PROTOCOL.md),
[streams](../docs/SESSION_STREAMS.md),
[timing](../docs/SESSION_TIME.md) and [current limits](../docs/PROGRESS.md).

## Parallel web Sessions

`ba_sessions:request/1` accepts `list_sessions`, `new_session`, `close_session`,
and the existing Device API commands with an optional `session` field. Replies
include `session_id` and `sessions`. Omitting the field targets the first open
Session. Native hosts continue to use the default single-Session API.

Additional Session trees share identity, Session memory and Reception sockets, with
separate membership, clock, chat and media state. Closed Owner Sessions can be
reopened with their invitation. The open-tab manifest restores after shutdown.

`forget_saved_session` removes this Device's saved Session entry, return link and
cached privilege policy. An ID-only marker prevents observations or old return
records from restoring it. Explicitly using its invitation remembers it again.
Leave keeps privileges; Forget discards the local copy. Other Devices retain
their own policies and may supply privileges on a later Join; the creator's
inherent privileges follow from the invitation and its unchanged Device key.

After compiling the core at repository root, run the focused disposable test:
`python3 tests/control/parallel-sessions-smoke.py`. It starts a local Reception
service using the existing compiled Phoenix artifacts; it never loads app keys.

Device permissions are shared across Sessions in the current profile. They start
OFF after Device/permission-owner restart and cannot be enabled by history replay.
System-audio broadcast intent remains per Session. Default Mac/iOS PCM playback and microphone capture use generation fencing and
acknowledged native stops. A failed stop keeps consent OFF and blocks regrant.
Matching native helpers must be rebuilt before testing. System-audio role-loss,
optional backends and crash recovery remain incomplete; see
`../../docs/CONSENT_ENFORCEMENT.md`.
