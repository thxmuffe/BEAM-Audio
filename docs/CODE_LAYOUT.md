# Current code layout

This describes the working builds, not a proposed reorganization.

| Location | Responsibility |
| --- | --- |
| `src/` root | ba_device application, root supervisor, entry point |
| `src/audio/` | Erlang engine lifecycle, stream control, diagnostics |
| `src/network/` | Authentication, invitation/Session scope, neighbours, gossip, routing, Reception clients |
| `src/device/` | Device configuration, consent, requests, clock, monitoring |
| `src/bridge/` | Shared Device API, pushed views, host bridges; native host pieces in `platforms/` |
| `src/cli/` | Headless CLI and its command modules |
| `src/webapp/` | Independently built local HTTP bridge, not the product frontend |
| `src/styles/` | Shared artwork |
| `native/audio_engine/` | C++ media engine; OS bindings in `platforms/`, shared media in `core/` |
| `services/reception/` | Independently deployed introduction/opaque routing service |
| `test/`, `tests/` | Core unit tests; cross-component/integration checks |
| `scripts/`, `builds/` | Repository tooling; ignored generated artifacts |
| Sibling OpenSound `src/Apps/` | Product apps, shared frontend, branding and packaging |

The root `rebar.config` explicitly selects Erlang source directories; DeviceWeb,
the native engine and Reception have their own builds. Core builders must not
require the product checkout. Product builders resolve BEAM_AUDIO_ROOT.

Each local invitation/gossip scope has a ba_session_sup tree under ba_session_trees_sup. Its parent
ba_sessions_sup also owns the coordinator; they restart together. Device-wide
identity/configuration and Reception connections remain outside that group. Read [architecture](ARCHITECTURE.md)
and the [ownership report](OTP_OWNERSHIP.md) before changing failure boundaries.
Runtime modules keep their stable names; folders do not define Erlang namespaces.
Completed moves and speculative layouts are in [old stuff](old-stuff/2026-12-07/README.md).
