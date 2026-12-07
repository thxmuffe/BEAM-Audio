# Current plan

Current design: [ARCHITECTURE](ARCHITECTURE.md). Implemented work and validation
limits: [PROGRESS](PROGRESS.md). Historical plans and unselected ideas are in
[old stuff](old-stuff/2026-12-07/README.md); they are not current requirements.

## Now

1. Clean outdated documentation and confirmed leftovers. Keep current design
   separate from implementation gaps. Preserve identities and unrelated work.
2. Review OTP ownership and report findings before changing restart/lifetime
   policy. See [ownership review](OTP_OWNERSHIP.md).
3. Resolve the design/code discrepancies below with the owner. Reuse, module
   boundaries and dependency restructuring are deferred until design is clear.

## Current gaps

- **Kick versus Ban:** current code exposes persistent Ban/Unban and maps saved
  `kick_everyone` to `ban`. The workspace design requires Kick (return allowed)
  and a distinct Kick everyone privilege. This needs a deliberate behaviour and
  saved-state change, not a documentation-only rename.
- **OTP ownership:** Registry/process-group restart dependencies, standalone
  engine publication ownership and asynchronous Session work need review.
- **iPhone network changes:** logs show reconnects with identical recorded
  Wi-Fi path properties. Check gateway/address/route changes before narrowing
  reset policy. The diagnostic fields alone do not prove a cellular switch.
- **Playback validation:** existing graph counters can prove one successful
  playback run but do not by themselves prove an interruption-free test phase.
  Improve assertions using interval snapshots before adding new telemetry.
- **Physical/platform checks:** software timing is not speaker synchronization.
  Locked-iPhone broadcast recovery, network handover, Windows behaviour and
  package minimum-OS compatibility remain validation questions, not successes.

## Next

After the design gaps are settled, choose one small implementation batch with
its focused checks. No broad rearrangement, new monitoring subsystem, backend
replacement or compatibility migration is included in this cleanup.

## Direct transport

Ordinary Session data and media belong on Device-to-Device paths. Reception
provides introduction/setup, not an application relay. Review actual fallback
sends before claiming that every current path follows that boundary. The old
TURN deployment proposal is archived; no deployment change is requested.
