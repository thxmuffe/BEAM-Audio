# Code layout: one folder per part of the system

PLAN item 6 (owner 2026-11-29). The folders below are in place; the renames and
removals in "Steps" are still to come. When they are done, this file describes
the layout as it is.

The model: Devices talk in gossip, directly or through Reception. A Session is
only the namespace of one invitation link. Every Device behaves the same, a
helper like an Inspector included: it is a Device without audio. Erlang decides
and connects; native code owns the audio.

A Device is one app process with three layers: its UI, the BEAM runtime
(`src/<part>/`) and the native audio engine (`native/audio_engine`). The apps that
put them together are in `src/Apps/<platform>` (OpenSound),
`apps/device_web` and `src/cli`.

## Rules for the refactor

- **Only the newest format of everything (owner 2026-11-29).** Old invitation
  links, saved-state migrations and old wire spellings are removed. Every Device
  must run the same build.
- **Identity stays.** The Keychain/identity storage identifiers and the
  identity seed are not formats. Changing them would create a new Device
  Identity.
- **One messaging path comes after the refactor.** The link protocol
  (`ba_session_control*`) only moves for now; it is replaced later.
- **One step at a time.** Each step is a move or a rename plus its tests and
  docs. Claude stops after each step so the owner can test and commit.

## Layout

```
rebar.config            builds the Device runtime (ba_core); unit tests in test/
src/                    ba_app, ba_sup, ba_runtime, ba_core.app.src   (Erlang only)
  audio/                engine/  streams/  diagnostics/
  network/              protocol/  gossip/  reception/  invitation/  authentication/
  device/               (own resources)  configuration/  clock/  requests/  monitoring/
  bridge/               native JSON bridges, Device API, view stream;  platforms/
  cli/                  launcher and ba_cli*
  styles/               logo artwork; shared styles for tooling later
native/audio_engine/    core/ (C++ engine)  platforms/{macOS,iOS,Windows}
apps/device_web/        DeviceWeb: the browser's bridge (rebar3, own build)
services/reception/     the Reception on Render (Elixir, own build)
```

Conventions this follows: an OTP application at the root (`rebar.config`,
`src/`, `test/`, `_app`/`_sup` modules); the usual top-level homes for other
components (`native/` for native code, `apps/` for further OTP applications,
`services/` for deployed services); folders grouped by feature. Protocol names
are the standards' own (COSE, CBOR, ICE, STUN, SNTP, Trickle). Product words
stay where they are the approved vocabulary: Reception is what WebRTC calls a
signaling server and libp2p a rendezvous point; a Session is what others call
a room.

### Top: the Device runtime
ba_app, ba_sup, ba_runtime: the OTP application, the root supervisor and the
runtime start.

### `bridge/`: between the BEAM and the app around it
| Today | Becomes | Responsibility |
|---|---|---|
| ba_bridge, ba_ios | same | JSON line bridges (Mac pipes, iPhone loopback), app lifecycle |
| ba_device_api | ba_device_api | the one list of UI and CLI commands |
| ba_view_stream | ba_view_stream | what a window shows, pushed on change |

`bridge/platforms/<platform>/` is the native side of the bridge: the iOS
in-process BEAM (`ba_beam.c`) and the identity storage (Apple Keychain,
Windows).

### `device/configuration/`: what every Device restores at start
| Today | Becomes | Responsibility |
|---|---|---|
| ba_settings | ba_settings | settings.config, launch configuration |
| ba_device_store | ba_device_store | small checkpoints |
| ba_device_config | ba_device_config | how this Device answers: consent and request policies (Always, Ask, No), pending approvals, undo/redo, presets |
| ba_saved_sessions | ba_saved_sessions | remembered Sessions, links and last-seen names |

### `device/`: this Device's own resources
| Today | Becomes | Responsibility |
|---|---|---|
| ba_device_permission | ba_device_permission | execution checks for local uses |
| ba_device_label | ba_device_label | display name and OS metadata |
| ba_device_handler, ba_device_sup, ba_device_worker_sup | same | capabilities and the audio Worker |
| ba_device_state | ba_device_state | consent, capabilities, exclusions, the UI snapshot |
| ba_playback_control | ba_playback_control | Music control on this Device |

### `device/requests/`: how every request is handled
The one pipeline: authenticate, authorize, the executor of the kind, approve.
How this Device answers (policies, the person's approval) is in `configuration/`.
| Today | Becomes | Responsibility |
|---|---|---|
| ba_requests | done | the request/approval pipeline |
| ba_request_board | done | signed request entries |
| ba_privileges | done | asking for, giving and taking privileges; their promises; the request board's answers |

### `network/authentication/`: who wrote a message, and whether it holds the link
| Today | Becomes | Responsibility |
|---|---|---|
| ba_authentication | done (from ba_session_passport and ba_device_store) | the Device key pair, invitation key, join certificates, envelope key, signed documents |

### `network/gossip/`: how messages behave
The rules: records and who may write them, newest revision wins, promises and
observations, lifetimes, digests, anti-entropy and when to send.
| Today | Becomes | Responsibility |
|---|---|---|
| ba_gossip | done | records, digests, anti-entropy |
| ba_trickle, ba_observations | same | send timing, weighted observations |
| ba_join | done | entering and leaving one link's gossip ring: create, join, leave, kick everyone |
| ba_chat | done | chat lines and local notices |

### `network/protocol/`: how messages are formed, sent and received
| Today | Becomes | Responsibility |
|---|---|---|
| ba_cose, ba_hex, ba_json | same | COSE framing (CBOR, signing and sealing), wire IDs, bounded JSON |
| ba_direct_path | done | direct ICE/STUN paths to neighbours (ex_ice) |
| ba_session_control, ba_session_control_protocol | same (moved only) | signed link protocol, replaced later |

Reception is its own part below. Audio's ICE runs in the native engine
(libjuice), configured from `audio_engine/`.

### `network/invitation/`: invitation links and one link's namespace
| Today | Becomes | Responsibility |
|---|---|---|
| ba_invitation | done | the link format (v6 only), the Session ID, the Reception mailbox |
| ba_session | done (was ba_session_membership) | this Device in one Session: the one process owning the link context, privileges, board, records and neighbours |
| ba_session_records | done | Session records that grant holders write: name, Response time setting |
| ba_session_scope | ba_session_scope | local namespace per link |
| ba_sessions | ba_sessions | open Sessions (tabs) on this Device; always at least one, each in its own scope |
| ba_session_sup, ba_session_runtime_sup | same | supervision per Session |

### `device/clock/`: synchronisation between Devices
| Today | Becomes | Responsibility |
|---|---|---|
| ba_clock | done | UTC by SNTP; monotonic → UTC mapping |
| ba_clock_mapping, ba_clock_sup | done | |
| ba_sntp | ba_sntp | |
| ba_response_time | ba_response_time | the Session's playback delay and its measurement |

### `network/reception/`: everything that goes through Reception (Render)
| Today | Becomes | Responsibility |
|---|---|---|
| ba_reception | done | Reception connections of one Session, its view, send |
| ba_reception_connection | done | one authenticated WebSocket |
| ba_reception_sup | done | |

The Reception service is `services/reception` (Elixir app `reception`,
WebSocket at `/reception`, authentication domain `beamaudio-reception/v1:`).
Its local builds go to `builds/Reception/` (`mix/`, `deps/`, `release/`).
Render builds the image itself from the repository with the service's
Dockerfile (`render.yaml` at the repository root), so nothing in `builds/` is
deployed.

### `audio/streams/`: the OTP part that builds audio stream channels
| Today | Becomes | Responsibility |
|---|---|---|
| ba_audio_sup | ba_audio_sup | supervisor for engine, sources and media |
| ba_audio_receiver | ba_audio_receiver | subscriptions and publications |
| ba_media_session | ba_media_session | key exchange and ICE for one stream |
| ba_subscription | ba_subscription | saved subscriptions |
| ba_audio, ba_audio_source, ba_audio_capture | same | local publications and ON AIR capture |
| ba_audio_worker | ba_audio_worker | the Device's audio Worker |
| ba_stream_format | ba_stream_format | offers, descriptors (FLAC over SRTP) |

### `audio/engine/`: the Erlang owner of the native engine
| Today | Becomes | Responsibility |
|---|---|---|
| ba_audio_engine | ba_audio_engine | engine port, commands, clock mapping, crash reports |
| ba_audio_route | ba_audio_route | ICE configuration, network changes |
| ba_native_env | ba_native_env | the engine's environment without secrets |

### `device/monitoring/` (every Device can monitor; audio's own in `audio/diagnostics/`)
| Today | Becomes | Responsibility |
|---|---|---|
| ba_monitor | ba_monitor | Session observation for monitor and Inspectors |
| ba_audio_diagnostics, ba_audio_observer | same | audio projections, levels |
| ba_inspection | ba_inspection | capability and log reads |
| ba_diagnostics | ba_diagnostics | failure counters |
| ba_crash_notices | ba_crash_notices | crashes to chat |

### `src/cli/`
The command-line Device: its launcher (`beam-audio`, `build.sh`) and its
Erlang modules (ba_cli, ba_cli_device, ba_cli_monitor, ba_cli_store), which
are part of ba_core.

### `native/audio_engine/`
`core/`: the platform-independent C++ engine (speaker and timing, capture, FLAC,
SRTP, ICE, recovery, control terms, crash reports). `platforms/<platform>/`:
the OS audio input and output (Core Audio, RemoteIO with the shared audio
session and the broadcast extension, WASAPI).

## Leftovers removed in the steps

- `ba_saved_sessions:migrate/1` (saved Devices and groups from earlier versions).
- `ba_device_store`'s handling of older Session records and the migration
  clean start.
- Old wire spellings of privileges: `owner` → `grant`, `stream_publish` →
  `on_air`, `end_session` → `kick_everyone`. Also the settings key
  `moderator_requests` → `rights_requests`.
- Docs that describe removed designs are rewritten or removed: SESSION_CONTRACT,
  SESSION_MEMBERSHIP, DEVICE_HANDLER, TEST-TRIAGE-2026-11-19,
  WINDOWS-AUDIO-2026-11-18, WEBRTC_OUTPUT_TIMING. ARCHITECTURE and NAMING
  follow this layout.

## Steps (Claude stops after each)

1. **Done 2026-11-29.** Files moved into these folders, with no renames and no
   code changes; `src/Audio` became `native/audio_engine` (`engine/` → `core/`,
   `adapters/` → `platforms/`). `ba_session_membership` waits in
   `invitation/` until step 6 splits it.
2. **Done 2026-11-29.** Reception: the renames; "desk" and the Reception
   sense of "relay" are gone from code, tests and the web app
   (`receptions` in invitations, the API and settings; `BA_RECEPTION_BIND/PORT`;
   only `/reception`); the service folder and builds; the probe's checks for
   long-gone modules.
6d. **Done 2026-11-29.** Owner's review choices: components with their own
   build out of `src/` (`native/audio_engine`, `apps/device_web`,
   `services/reception`), `audio/diagnostics/`, `network/communication` →
   `network/protocol`.
6c. **Done 2026-11-29.** Grouping (owner): `audio/` (engine, streams,
   native C++), `network/` (communication, gossip, reception, invitation,
   authentication), `device/` (configuration, clock, requests, monitoring:
   every Device can monitor), `bridge/` with DeviceWeb as `bridge/web/`,
   `cli/`, `reception_service/`, `styles/` (was Branding); everything lower
   case.
6b. **Done 2026-11-29.** Flat layout (owner): the parts moved from
   `src/control/src/` to `src/`, the build to the root `rebar.config` (unit
   tests in `test/`), new `configuration/`, the CLI to `src/cli/`, the native
   bridge pieces to `bridge/platforms/`; `src/control/_build` and the old root
   rebar files removed.
2b. **Done 2026-11-29.** New parts `communication/`, `requests/` and
   `authentication/`; `ba_authentication` takes the keys, join certificates
   and signed documents from `ba_session_passport` and the identity from
   `ba_device_store`.
3. **Done 2026-11-29.** Clock: `ba_session_clock*` → `ba_clock`,
   `ba_clock_mapping`, `ba_clock_sup` (and their tests).
4. **Done 2026-11-29.** Invitation: `ba_invitation` (v6 links only, 128-bit
   secrets), `ba_json` for bounded JSON, `permission/1` gone; the unscoped
   "default" tab is gone: every Session, the CLI's included, runs in a tab's
   own scope.
5. **Done 2026-11-29.** `ba_gossip`, `ba_join`, `ba_chat`, `ba_direct_path`,
   `ba_requests`, `ba_request_board` (and their tests). Scoped processes keep
   the global name tag `{ba_session,Scope,Name}`: a tab's namespace.
6. **Done 2026-11-29.** `ba_session_membership` → `ba_session`, one process
   whose logic is split into `ba_privileges` (privileges and the board) and
   `ba_session_records` (name, Response time): one owner of the state, no
   cross-process calls.
7. **Done 2026-11-29.** `ba_app_session` → `ba_device_state`, `ba_contacts` →
   `ba_saved_sessions` (settings key `saved_sessions`; the per-Session store
   record is `held_privileges`); migrations removed: the settings import from
   old binary files, `migrate/1`, store version 1 (anything not current is
   dropped).
8. **Done 2026-11-29.** `ba_media_session`, `ba_audio_worker`,
   `ba_stream_format`, `ba_monitor`, `ba_crash_notices`.
9. **Done 2026-11-29.** Privileges travel by name (`grant`, `on_air`,
   `kick_everyone`); the policy key is `rights_requests`.
10. Docs: ARCHITECTURE, NAMING and TERMINOLOGY; removal of outdated documents.
