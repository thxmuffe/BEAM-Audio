# Code layout: one folder per part of the system

Proposal for PLAN item 6 (owner 2026-11-29), for review before anything moves.
After the refactor this file describes the layout as it is.

The model: Devices talk in gossip, directly or through Reception. A Session is
only the namespace of one invitation link. Every Device behaves the same. Erlang
decides and connects; native code owns the audio.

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

## Target layout

All Erlang goes under `src/control/src/<part>/` (one OTP application, ba_core).
`src/Audio/` keeps the native code only: the C++ engine and the platform
adapters. Today the Erlang audio control sits in `src/Audio/control/`, so the
audio parts are split across two roots. AGENTS.md changes to match.

### `device/`: this Device, its hardware, settings and consent
| Today | Becomes | Responsibility |
|---|---|---|
| ba_settings | ba_settings | settings.config, launch configuration |
| ba_device_store | ba_device_store | identity key pair, small checkpoints |
| ba_device_config | ba_device_config | consent and request policies, undo/redo, presets |
| ba_device_permission | ba_device_permission | execution checks for local uses |
| ba_device_request | ba_device_request | the one request/approval pipeline |
| ba_device_label | ba_device_label | display name and OS metadata |
| ba_device_handler, ba_device_sup, ba_device_worker_sup | same | capabilities and the audio Worker |
| ba_app_session | ba_device_state | consent, capabilities, exclusions, the UI snapshot |
| ba_contacts | ba_saved_sessions | remembered Sessions, links and last-seen names |
| ba_playback_control | ba_playback_control | Music control on this Device |

### `host/`: starting the runtime and talking to the UI
| Today | Becomes | Responsibility |
|---|---|---|
| ba_app, ba_sup, ba_runtime | same | application and root supervisor |
| ba_bridge, ba_ios | same | JSON line bridges (Mac pipes, iPhone loopback) |
| ba_device_api | ba_device_api | the one list of UI and CLI commands |
| ba_view_stream | ba_view_stream | what a window shows, pushed on change |

### `gossip/`: communication between Devices
| Today | Becomes | Responsibility |
|---|---|---|
| ba_session_gossip | ba_gossip | records, digests, anti-entropy |
| ba_direct | ba_gossip_direct | direct ICE paths to neighbours |
| ba_trickle, ba_observations, ba_cose | same | send timing, weighted observations, COSE framing |
| ba_session (join/create/leave/kick everyone) | ba_join | entering and leaving one link's gossip ring |
| ba_session_privileges + privilege parts of ba_session_membership | ba_privileges | privilege promises, requests, grants |
| ba_session_board | ba_request_board | signed request entries |
| ba_session_chat | ba_chat | chat lines and local notices |
| ba_session_control, ba_session_control_protocol | same (moved only) | signed link protocol, replaced later |

### `session/`: invitation links and one link's namespace
| Today | Becomes | Responsibility |
|---|---|---|
| ba_session_passport | ba_invitation | links, Session id, keys, join certificates |
| rest of ba_session_membership (name, Response time setting, invite) | ba_session_records | Session records that grant holders write |
| ba_session_scope | ba_session_scope | local namespace per link |
| ba_sessions | ba_sessions | open Sessions (tabs) on this Device |
| ba_session_sup, ba_session_runtime_sup | same | supervision per Session |

### `clock/`: synchronisation between Devices
| Today | Becomes | Responsibility |
|---|---|---|
| ba_session_clock | ba_clock | UTC by SNTP; monotonic → UTC mapping |
| ba_session_clock_mapping, ba_session_clock_sup | ba_clock_mapping, ba_clock_sup | |
| ba_sntp | ba_sntp | |
| ba_response_time | ba_response_time | the Session's playback delay and its measurement |

### `reception/`: everything that goes through Reception (Render)
| Today | Becomes | Responsibility |
|---|---|---|
| ba_session_desks | ba_reception | Reception connections of one Session, its view, send |
| ba_relay | ba_reception_connection | one authenticated WebSocket |
| ba_desk_connections_sup | ba_reception_sup | |

The Reception service itself (`src/Services/ReceptionDesk`) becomes
`src/Services/Reception`.

### `streams/`: the OTP part that builds audio stream channels
| Today | Becomes | Responsibility |
|---|---|---|
| ba_audio_sup | ba_audio_sup | supervisor for engine, sources and media |
| ba_audio_receiver | ba_audio_receiver | subscriptions and publications |
| ba_engine_media_session | ba_media_session | key exchange and ICE for one stream |
| ba_subscription | ba_subscription | saved subscriptions |
| ba_audio, ba_audio_source, ba_audio_capture | same | local publications and ON AIR capture |
| ba_device_audio | ba_audio_worker | the Device's audio Worker |

### `transport/`: stream format and routes
| Today | Becomes | Responsibility |
|---|---|---|
| ba_audio_stream_protocol | ba_stream_format | offers, descriptors (FLAC over SRTP) |
| ba_audio_route | ba_audio_route | ICE configuration, network changes |
| ba_audio_engine, ba_native_env | same | owner of the native engine port |

### `monitoring/`
| Today | Becomes | Responsibility |
|---|---|---|
| ba_session_monitor | ba_monitor | Session observation for monitor and Inspectors |
| ba_audio_diagnostics, ba_audio_observer | same | audio projections, levels |
| ba_inspection | ba_inspection | capability and log reads |
| ba_diagnostics | ba_diagnostics | failure counters |
| ba_session_log_h | ba_crash_notices | crashes to chat |

### `helpers/`
ba_hex. Everything else listed above has found an owning part.

### `cli/`
Stays as it is (ba_cli, ba_cli_device, ba_cli_monitor, ba_cli_store).

## Leftovers removed with the move

- v5 invitation links (`ba_session_passport`, about 40 lines) and
  `permission/1`, plus the other pre-4d mappings.
- `ba_contacts:migrate/1` (saved Devices and groups from earlier versions).
- `ba_device_store`'s handling of older Session records and the migration
  clean start.
- The "default" Session scope that predates Session-named scopes
  (`ba_sessions`, `ba_sup`).
- Old wire spellings of privileges: `owner` → `grant`, `stream_publish` →
  `on_air`, `end_session` → `kick_everyone`. Also the settings key
  `moderator_requests` → `rights_requests`.
- Vocabulary: "desk" (about 240 places, including settings and the
  invitation's `desks` field) → Reception. The probe's checks for long-gone
  modules (`par…vi`, `legacy_cluster`).
- Docs that describe removed designs are rewritten or removed: SESSION_CONTRACT,
  SESSION_MEMBERSHIP, DEVICE_HANDLER, TEST-TRIAGE-2026-11-19,
  WINDOWS-AUDIO-2026-11-18, WEBRTC_OUTPUT_TIMING. ARCHITECTURE and NAMING
  follow this layout.

## Steps (Claude stops after each)

1. **Done 2026-11-29.** Moved the files into the folders, with no renames and
   no code changes. `ba_session_membership` waits in `session/` until step 6
   splits it.
2. Reception: the renames, desk → reception everywhere, the invitation field.
3. Clock renames.
4. Session: ba_invitation, removal of v5 and pre-4d leftovers and of the
   default scope.
5. Gossip: ba_gossip, ba_gossip_direct, ba_join, ba_chat, ba_request_board.
6. Split ba_session_membership into ba_privileges and ba_session_records.
7. Device: ba_device_state, ba_saved_sessions, removal of migrations.
8. Streams, transport and monitoring renames.
9. Wire spellings and settings keys.
10. Docs: ARCHITECTURE, NAMING and TERMINOLOGY; removal of outdated documents.
