# Session admission and privileges

The invitation is the bearer boundary. Stable Device identity, Session privileges
and current network connections have separate lifetimes. There is no authoritative
global roster: a Device knows its own observations and the Devices it meets.

## Current design

- A grant holder gives and takes privileges, including grant itself.
- Privileges are signed promises the holder follows; peers do not independently
  verify the claimed privilege. They do verify message authenticity/admission.
- `on_air` permits system-audio publication. Microphone use requires local consent.
- Kick asks a Device to leave; the invitation still permits returning.
- Kick everyone requires `kick_everyone`. Leave/disconnection/shutdown keep privileges.
- No offline quorum, external authority registry or permanent Ban mechanism is
  required by the current design.

Device permissions belong to the local user and shared Device configuration.
They are not granted by entering a Session or receiving Session privileges.

## Implementation gap

Current ba_privileges/ba_session/Device API implement `ban` and Ban/Unban,
including a permanent-ID refusal and a saved `kick_everyone` → `ban` conversion.
This differs from the design above. Do not describe that behaviour as Kick or
remove its persisted state incidentally during cleanup.

## Invitations and return

The current link is `beamaudio://s/<ticket>` (v6). It contains the creator key,
nonce, bearer secret and Reception addresses; the Session ID derives from the
creator key and nonce. The link is a credential, not an encrypted message.
Retain BA_IDENTITY_SEED and private BA_STATE_DIR to retain Device identity.
Only the current invitation format is supported.

Saved links and Session memory allow a Device to return. Forget is a local
explicit removal of saved Session intent; transient link failure is not Forget.
Session tabs have independent scoped workers and share Device configuration.
Use the [CLI](../src/cli/README.md) for current create/join/leave commands.
