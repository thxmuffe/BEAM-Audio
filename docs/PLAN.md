# Current plan

Updated 2026-12-15. See [progress and validation](PROGRESS.md) for completed
work, [design](DESIGN.md) for the architecture and [CLI usage](../src/cli/README.md)
for reproducible checks.

## Now

Communication design is [under review](COMMUNICATION.md). Before extracting
code, agree on the observable results of publication and requests, starting
with revision conflicts and partial answers.
Keep new protocol choices typed internally and convert at the wire boundary.
The focused Dialyzer check passes. Full runtime coverage remains open.

**100-Device playback and backup coverage.** See the
[diagnostic comparison](PROGRESS.md#playback-under-load--2026-12-14).
The original four-neighbour regression remains open. Keep its thresholds
and the 200 ms interruption and primary promotion checks unchanged.

Primary stall tracking and route validation are implemented. The earlier
[diagnostic](PROGRESS.md#primary-tracking-and-route-repair--2026-12-14)
ended with all 99 listeners playing and no primary cycles. Loss remains.

1. Investigate listener 9's lost frames during the [30-to-10 run](PROGRESS.md#safe-departures-diagnostic--2026-12-14).
   Safe decreased successfully with the elevated starting budget.
2. Check the ten dependent standby paths seen in the last graph. Correlate
   route changes, clock mappings and worker queue delays with loss at the
   time it occurs. Repeat the original regression before sign-off.
3. Prevent relay loops during route changes. Verify that a stream cannot
   return to a Device already on its upstream path, including when a backup
   becomes primary. The suspected loop during Azure shutdown remains unconfirmed.

Separate routing observation: Mac Web switched its primary from iPhone XR
to iPhone 12 mini and kept using the relay after Mac became a direct neighbour.
This extra hop alone does not establish a loop.

## Erlang coding and efficiency

Apply these incrementally when touching code. The first pass covers
items 1–6 in gossip processing. Step 7 is deferred by the owner. See [progress](PROGRESS.md).

1. Use typed atoms for finite choices. Encode and decode explicitly at
   protocol boundaries. Keep arbitrary identifiers binary.
2. Give fixed-shape maps a common constructor. Update existing keys with
   `:=` and use `=>` for new entries.
3. Match related fields together and use function clauses for distinct cases.
4. Keep process messages small and avoid capturing unrelated state in workers.
5. Reuse computed values and indexes. Avoid unnecessary intermediate lists,
   repeated appends and sorting to select a single result.
6. Specify module interfaces with types and specs. Check them with Dialyzer.
7. Profile representative workloads before substantial optimization.
   Measure gossip repair cost and allocations as retained state grows.

## Neighbourhood and gossip optimization

Implementation complete. The initial 3+2+2 join and two-broadcaster check
passed. No further optimization is scheduled. Final sign-off requires the
100-Device playback check above, three Windows suites and the 1,000-Device
regression on a host with at least 68 GB. The last full run had 48 passes,
one failure and four unavailable scenarios. See [results](PROGRESS.md#initial-neighbourhood-selection--2026-12-14).

## Network and transport

- Compare failed phone-to-ThinkPad ICE checks with the working Mac route.
  Collect Windows logs and CLI state, then compare school Wi-Fi and a
  hotspot when available. Check address and gateway changes during handover.
- Verify direct-first TURN fallback with a real relay and review port capacity.
  Audit ordinary control sends that still use Reception. The
  [join-only Reception proposal](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented)
  awaits review.
- Use the next large-session profiling run to compare monitor traffic and CPU
  at 128 Devices before considering changes to cryptography.

## Platform and audio checks

- Validate locked-phone broadcast recovery, hardware interruptions, speaker
  timing and failure traces against audible glitches. Photos playback worked
  on the iPhone and Mac. Music silence during broadcast remains unexplained.
- Test the optional iOS extension engine host with app playback, broadcast
  transitions, backgrounding and return to app playback. Check memory use
  and controller recovery. The Xcode switch remains off by default.
- Check remote and mixed-version relay behaviour, Windows and Linux null
  output, iOS and Windows runtime recovery, and minimum OS compatibility.
  Verify the graph controls and stream labels on touch and desktop.
- Measure packet waiting and 20 ms batching on phones, Linux and Windows.
  Measure battery use directly before claiming savings.

## Tooling and deferred decisions

- Remote microphone and speaker controls are deferred. The buttons are
  disabled placeholders. No remote open, close, mute or unmute requests
  are implemented, even with automatic approval enabled.

- Check the sender counter used by `audio-flowing`. Migrate remaining
  probe-based system checks to `beamaudio` as those checks are touched.
- Capture already anchors sample positions to Session time. Receivers
  apply the shared Response time. Moving the final presentation calculation
  to capture remains a design question. See [audio timing](DESIGN.md).
- Faster recovery and further battery work remain deferred.
- Keep live-only ban retention and saved privilege conversion separate from
  Kick and Leave. Broader module and dependency changes remain deferred.
