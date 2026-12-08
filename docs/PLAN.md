# Current plan

Current design: [ARCHITECTURE](ARCHITECTURE.md). Implemented work and validation
limits: [PROGRESS](PROGRESS.md). Historical plans and unselected ideas are in
[old stuff](old-stuff/2026-12-07/README.md); they are not current requirements.

## Now

PCS iPhone investigation: the network-change reset policy is fixed in source;
metadata/cellular-fallback changes with the same Wi-Fi addresses preserve working
paths. Build/restart the phone app to verify this stops neighbour-list cycling.
The phone–ThinkPad direct link still fails; recheck after that update using CLI
`inspect device --state` and `inspect logs --tail`. Do not change the UI to show
non-neighbours: its list intentionally shows accepted local neighbours. New
Inspect state reads and setup diagnostics require updated target runtimes.

The retained 16-Device failure is traced to stale capture monitors during
off-air; monitor cleanup and pending-stop reconciliation are fixed locally.
The cleanup step also accepts the CLI kill command's list reply. Confirm with
the next owner-run regression; preserve retained logs as before.

Audio command, mute-confirmation and observer diagnostic jobs now have local
owner links/monitors and joined cancellation on normal shutdown.

The local graph now patches changed fields directly, with no rebuild or graph
sampler. Copies are returned on request; Devices publish their own clock and
bounded counter updates. Keep module boundaries unchanged until responsibilities
are reviewed against this data ownership. Reception should do only the minimum
setup needed to get Devices talking; audit remaining ordinary-control fallback
callers separately. Bans remain deferred.

Regression playback selects the shared native null-output adapter, retaining
full decode/render/meter checks without opening OS speakers. Qualify Windows
and Linux builds when those targets are next built.

The 16-Device publication/notification race is fixed locally. Preserve runtime
logs for any subsequent failure. The later off-air failure is now traced to
stale capture monitors, as recorded above. Test cleanup now runs before the next test;
audio phases always attempt off-air, falling back to publisher teardown.
The 64-Device test exposed a fixture clock misconfiguration; generated settings
now select local SNTP. Qualify this on the next owner-run regression.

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
