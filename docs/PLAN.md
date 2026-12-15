# Current plan

Updated 2026-12-16. See [progress and validation](PROGRESS.md) for completed
work, [design](DESIGN.md) for the architecture and [CLI usage](../src/cli/README.md)
for reproducible checks.

## Now

All 47 available suites [passed on macOS](PROGRESS.md#test-scope--2026-12-16).
Three Windows suites and the separate load regressions remain outside that result.

**Proposed next step — locate the first playback loss during departures.**
In the [30-to-10 diagnostic](PROGRESS.md#safe-departures-diagnostic--2026-12-14),
Safe decreased as expected with an elevated starting budget. Listener 9
added 438,528 missing frames. The final snapshot cannot say when that
happened. Start here because the smaller case isolates one affected listener.

1. Repeat the [departure check](../tests/control/README.md#safe-decrease-after-departures)
   with timestamped CLI measurements around departures and Response time
   changes. Find the first increase in missing frames and compare it with
   primary changes, standby availability, clock mappings and queue delays.
   Record any measurements the CLI cannot provide. Keep thresholds unchanged.
2. Investigate the ten standby paths that passed through their own listener from the [earlier diagnostic](PROGRESS.md#primary-tracking-and-route-repair--2026-12-14).
   Distinguish no standby, a shared upstream relay and a cycle. Verify that
   route changes and promotion never return a stream to its own listener.
   The suspected loop during Azure shutdown remains unconfirmed.
3. Repeat the [100-Device regression](PROGRESS.md#playback-under-load--2026-12-14)
   with the original four-neighbour fixture. Report playback and standby
   independence separately. The [playing check](../src/cli/ba_cli_graph.erl)
   checks active paths and listener measurements. It does not require an
   independent backup at every listener. Keep the separate 200 ms interruption
   and primary promotion checks unchanged.

Separate routing observation: Mac Web switched its primary from iPhone XR
to iPhone 12 mini and kept using the relay after Mac became a direct neighbour.
This extra hop alone does not establish a loop.

## Communication design for discussion

Before extracting a library, agree on two observable outcomes in the
[communication draft](COMMUNICATION.md#what-newest-means-today).

- What should two receivers return when the same author sends different
  values at the same revision in opposite orders?
- What should a caller receive when some replies arrive and a return path
  breaks? Specify the partial result and stopping reason.

Compare brute and optimized gossip for eligible records under the same
delivery assumptions. Test request completion separately. Keep repository extraction
and changes to authentication pending that review.

## Erlang coding and efficiency

Apply these incrementally when touching code. The first pass covers
items 1–6 in gossip processing. Focused Dialyzer checks passed. Full runtime
coverage remains open. Step 7 stays deferred. See [progress](PROGRESS.md).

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
regression on a host with at least 68 GB. See the [last full run](PROGRESS.md#initial-neighbourhood-selection--2026-12-14).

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
  Check [graph stability](PROGRESS.md#graph-positions--2026-12-16) on touch and
  desktop. Start and stop audio with the same Devices, then join or leave.
  Check both scopes, dragged cards, zoom, labels and Fit.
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
