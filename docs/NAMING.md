# Names

Product and component names, and the rules renames follow. Folders and modules
are in [CODE_LAYOUT.md](CODE_LAYOUT.md); words in [TERMINOLOGY.md](TERMINOLOGY.md).

## Current names

- Core modules/processes/native exports: `ba_`; application: `ba_core`;
  facade: `ba_runtime`; configuration: `BA_*`.
- One open Session: `ba_session` (this Device in it), tabs: `ba_sessions`,
  local namespace: `ba_session_scope`.
- Devices hold privileges `grant`, `on_air` and `kick_everyone`; there are no
  roles. Manager and Inspector are process names, not kinds of Device.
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
