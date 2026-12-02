# Names

Product and component names, and the rules renames follow. Folders and modules
are in [CODE_LAYOUT.md](CODE_LAYOUT.md); words in [TERMINOLOGY.md](TERMINOLOGY.md).

## Current names

- Core modules/processes/native exports: `ba_`; application: `ba_device`
  (renamed from `ba_core` on 2026-12-02; starting it starts the Device);
  root supervisor: `ba_device_sup`; entry point: `beamaudio`; configuration: `BA_*`.
- Per Session: `ba_session_sup`, and this Device's Device Handler
  `ba_session_device_handler` under `ba_session_device_sup`.
- One open Session: `ba_session` (this Device in it), tabs: `ba_sessions`,
  local namespace: `ba_session_scope`.
- The command-line tool is `beamaudio-cli`, shortened to **CLI**. Its command
  is `beamaudio`. An independent Device opened for observation is labelled CLI
  plus the platform, for example **CLI Mac**.
- Devices hold privileges `grant`, `on_air` and `kick_everyone`; there are no
  roles. Manager is a process name. The CLI uses ordinary Devices.
- UI package: `OpenSoundKit`; commercial applications: OpenSound.
- Invitations: `beamaudio://s/<ticket>` (v6, 2026-11-17) only; earlier formats are rejected (2026-11-29).

## Compatibility and installation

This is an explicit breaking namespace migration, including signed domains,
control fields, data-channel labels and platform application/storage identifiers.
Old binaries and old signed invitations do not become compatible by relabelling
UI text. Rebuild matching clients and Reception together and generate fresh
invitations. Do not introduce a parallel alias/protocol stack.

No installed application, user credential store or running public Reception is
modified by source edits or compilation. Renamed application/storage identifiers
can select a new platform identity/storage location after installation; existing
platform data is not deleted. The Windows standalone Web launcher now keeps its
own stable, DPAPI-protected Device identity per launch slot. This does not import
identities from earlier ephemeral web launches or from a native app.

Owner return depends on retaining `BA_IDENTITY_SEED` and `BA_STATE_DIR` for the
same Device. Never persist PIDs, sockets, audio buffers, clock observations or
local monotonic deadlines as ownership evidence.

Run `python3 tests/control/naming-check.py` to audit current project-owned paths
and text in both checkouts. The audit also checks Erlang module/file consistency.
