# Current plan

Updated 2026-12-14. See [progress and validation](PROGRESS.md) for completed
work, [design](DESIGN.md) for the architecture and [CLI usage](../src/cli/README.md)
for reproducible checks.

## Now

**100-Device playback and backup coverage.** See the
[diagnostic comparison](PROGRESS.md#playback-under-load--2026-12-14).
The original four-neighbour regression remains open. Keep its thresholds
and the 200 ms interruption and primary promotion checks unchanged.

1. Reproduce the false stall in the native regression suite. Track forward
   progress on the continuous primary even when a packet was predicted
   missing. Preserve promotion during genuine outages with standby repairs.
2. Check that promotions refresh provider paths, break reciprocal primary
   routes and restore sender clock reports. Include the intermittent case
   where a relay has only dependent neighbours. Check tone and packet
   progress as well as missing frames.
3. Isolate Automatic calibration traffic from budget changes. Test limiting
   healthy reports and avoid starting a new collection on every automatic
   adjustment. Preserve explicit recalibration and urgent increases.
   Compare startup and steady intervals with the same four-neighbour fixture.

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

- Check the sender counter used by `audio-flowing`. Migrate remaining
  probe-based system checks to `beamaudio` as those checks are touched.
- Capture already anchors sample positions to Session time. Receivers
  apply the shared Response time. Moving the final presentation calculation
  to capture remains a design question. See [audio timing](DESIGN.md).
- Faster recovery and further battery work remain deferred.
- Keep live-only ban retention and saved privilege conversion separate from
  Kick and Leave. Broader module and dependency changes remain deferred.
