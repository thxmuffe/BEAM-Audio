# Current plan

Current design: [ARCHITECTURE](ARCHITECTURE.md). Implemented work and validation
limits: [PROGRESS](PROGRESS.md). Historical plans and unselected ideas are in
[old stuff](old-stuff/2026-12-07/README.md); they are not current requirements.

## Now

Monitor collection replies now return only to the requesting Device, with
transport counts and optional regression caps. One Device-local graph now owns
published sections and ready snapshots; remote collections remain fresh.
Rerun the 128-Device test to
compare measured traffic and CPU; profile remaining bursts before changing
crypto. Bans remain deferred by the owner.

1. The four reviewed ownership issues now have local fixes: standalone engine
   statistics, Registry/pg recovery and temporary Device-owned work. See the
   [ownership review](OTP_OWNERSHIP.md) and [validation](PROGRESS.md).
2. Keep Session as an invitation/gossip namespace, not an independent actor;
   qualify failure recovery on target platforms when those builds are tested.
3. Reuse, module boundaries and dependency restructuring remain deferred.

## Current gaps

- **Ban retention:** Ban in live gossip is valid design; Kick is requested Leave,
  allowing rejoin unless banned. The current author persists ban records via
  `remember => true`; live-only retention and the saved privilege conversion
  need a separate focused change.
- **Recovery qualification:** local checks cover Registry/pg replacement, old
  resource/job teardown, fresh grants and pushed views. Active playback on
  iOS/Windows still needs platform validation.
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
