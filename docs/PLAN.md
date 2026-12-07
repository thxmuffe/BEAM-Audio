# Current plan

Current design: [ARCHITECTURE](ARCHITECTURE.md). Implemented work and validation
limits: [PROGRESS](PROGRESS.md). Historical plans and unselected ideas are in
[old stuff](old-stuff/2026-12-07/README.md); they are not current requirements.

## Now

1. Fix the OTP ownership issues incrementally, starting with standalone engine
   statistics ownership. See [ownership review](OTP_OWNERSHIP.md).
2. Define coordinated Registry/pg failure recovery, then address Session helpers
   that outlive their coordinator. No broad restart-policy change yet.
3. Reuse, module boundaries and dependency restructuring remain deferred.

## Current gaps

- **Ban retention:** Ban in live gossip is valid design; Kick is requested Leave,
  allowing rejoin unless banned. The current author persists ban records via
  `remember => true`; live-only retention and the saved privilege conversion
  need a separate focused change.
- **OTP ownership:** Registry/process-group restart dependencies and asynchronous
  Session helpers remain open. Standalone engines now use owner-directed events
  instead of a Session ETS publication; focused validation is recorded in PROGRESS.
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
