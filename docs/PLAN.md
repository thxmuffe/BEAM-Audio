# Current plan

Updated 2026-12-17. See [progress and validation](PROGRESS.md) for completed
work, [design](DESIGN.md) for the architecture and [CLI usage](../src/cli/README.md)
for reproducible checks.

## Now

**Prevent relay loops during route changes and standby promotion.** In the
[100-Device diagnostic](PROGRESS.md#primary-tracking-and-route-repair--2026-12-14)
all 99 primary chains reached the source. Of 97 listeners with held inputs,
10 had a standby chain through the listener itself. That snapshot does not
prove that packets circulated. The suspected loop during Azure shutdown
also remains unconfirmed.

1. Trace how a provider updates its advertised path when its primary changes.
   Check what the listener knows before accepting or promoting a standby.
2. Reproduce the smallest case where a downstream relay becomes an upstream
   candidate. Account for delayed path updates and simultaneous promotions.
3. Enforce the invariant that a stream cannot return to a Device already on
   its upstream path. Establish whether the existing [path checks](DESIGN.md#65-backup-paths-and-relaying)
   cover the transition as well as the settled route.

A shared upstream relay reduces redundancy. An extra hop may increase delay.
Neither alone is a loop.

## Next product direction for discussion

### Synth and DSP processes — agreed direction, 2026-12-17

Every Device keeps receiving the same input as today. Object audio and
distributed rendering come later.

**Agreed.**
- All sound generation moves out of the audio engine into a **synth**
  process. Today the 440 Hz test tone is written three times, once per
  platform shell (macOS, Windows, Linux); it becomes one generator.
- A **DSP** process is the interface to existing plug-ins: it receives a
  stream, runs a plug-in with parameters for this speaker and returns the
  result. Each Device later makes its own 3D from the original stereo.
- Synth and DSP each run **their own audio engine process** and send and
  receive ordinary streams. They can then move to another machine without
  code changes.
- They are children of the **main process**, not of a Device or Session.
  Today the application root is `ba_device_sup`, so a new root supervisor
  goes above it.
- OSC and MIDI input to the synth falls under the capture right.
- UI idea: synth, DSP and the Monitor appear in the graph as companions
  near their Device, with the streams between them visible.

**Open: how a synth stream enters a Session.**
- *A. Own participant.* The synth joins the Session with its own identity,
  using the same protocol as a Device. Its join differs: on the same machine
  it enters through its Device, keeps that one neighbour and publishes its
  Source. The Device relays it onward. Moved to another machine, it joins
  through Reception like anyone. The graph shows it as a node without extra
  work.
- *B. Local service.* The synth has no Session identity. The Device receives
  its stream over a direct path and publishes it as the Device's own Source,
  relaying it. Moving to another machine needs an address and key outside
  gossip.

**Steps once the open point is decided.**
1. Root supervisor above `ba_device_sup`; a synth child that owns its own
   engine (`ba_audio_engine:start_link/1` already starts a standalone engine)
   and a generator capture source in the engine core, the same tone.
2. The synth's stream reaches the Session (A or B).
3. Regression tests use the synth instead of `tone`; once it has proved as
   reliable, the tone is removed from the three shells.
4. A sweep, and signals scheduled at a Session time, for calibration.
5. OSC and MIDI input.
6. The DSP process, with LV2 first (most Devices are likely Linux or Android).
7. The graph companions.

### Distributed DSP and automatic acoustic calibration

The [November plan](old-stuff/2026-12-07/PLAN.md) put calibration on the same
distributed processing platform intended for later DSP. The proposal is to
build the smallest useful part of that platform through calibration. Review
existing DSP libraries and the owner's calibration approach before choosing
an algorithm or plug-in interface.

- **First audible experiment.** With Calibration consent, schedule a known
  signal on two speakers in turn. Use one stationary microphone to estimate
  relative arrival time and level at the listening position. Repeat to see
  how much the result varies. This measures the whole acoustic path,
  including distance. It cannot isolate hardware latency by itself.
- **Correction.** Apply per-output timing and gain corrections, then measure
  again. Compare the residual timing and level differences with the original
  spread. Separate repeatable offsets from clock drift and jitter.
- **Distributed work.** Let a Device request analysis from a capable,
  consenting provider. Start with analysis near the microphone. Demonstrate
  the same task on another Device using a native media path and explicit
  permission for any audio sent off the recording Device. Erlang coordinates
  work and receives bounded results. Samples stay native.
- **Scalable processing.** Extend to continuous processing only after deciding
  how to express latency, capacity and what happens when a worker leaves.
  Support existing DSP plug-ins, multichannel routing and eventually rendering
  objects or channels over calibrated speakers. Format choice remains open.

Today's Automatic Response time adjusts the shared playback budget from
listener measurements. It does not listen to speakers. Calibration consent
alone does not run an acoustic measurement.

### Progressive spatial rendering — research idea, 2026-12-16

Imagine one sound object moving through a room of 100 automatically
calibrated speakers. Can the streams gradually diverge by destination
without sending every object to every speaker or making the source render
100 separate outputs? This is a research question. No format, algorithm
or implementation sequence has been chosen.

- **Describe the scene.** An application supplies audio objects and timed
  trajectories. Keep the logical processing graph independent of where its
  processors run. Allow existing plug-ins, processors written for BEAM Audio
  and conventional audio applications connected through standard interfaces.
- **Send requirements upstream.** Explore whether a branch can summarize
  its speakers' spatial coverage, frequency range, timing and available
  processing using the Watch and fold pattern. What must a parent know to
  serve the branch without tracking every speaker?
- **Specialize audio downstream.** A native processor at a branch could
  forward objects unchanged, omit irrelevant ones or mix shared contributions
  into regional channels. Preserve separate signals wherever later rendering
  still needs them. Apply final timing and gain corrections at each output.
  How early must a new region receive an approaching object for a smooth handoff?
- **Choose where to process.** Network neighbours, acoustic regions and
  processing assignments can differ. A workstation could render for distant
  speakers. How should the Session adapt when a processor or relay leaves
  while preserving presentation deadlines?

For a fixed linear renderer, examine the matrix mapping input signals to
each region's speaker outputs. Its rank gives the minimum number of independent
intermediate channels for an exact linear factorization at that branch.
Compare central, per-speaker and progressive rendering for the same scene.
Measure traffic per link, processing cost, latency and acoustic error. Include
moving objects and the cost of changing the mix. A single moving object can
demonstrate routing, but testing mix reduction needs multiple independent sources.

### Synchronized playback on the source Mac

The [Mac tap](../native/audio_engine/platforms/macOS/engine_shell.mm) uses
`CATapUnmuted`. The original app plays immediately while remote listeners
follow Session time. The source Mac should play the same material exactly
once, through its native engine at the same target time as other listeners.

Investigate suppressing the original output during capture and feeding the
local player directly from the timestamped capture. Exclude engine playback
from recapture. Check normal output returns on stop, permission loss and
failure. Use acoustic measurements to compare the Mac and a remote speaker.
This supplies a useful source for calibration but a generated test signal
can exercise calibration independently.

### OS audio driver and shared engine

Explore a virtual audio output that other apps can select. Decide which
parts of the native engine belong in the OS audio component and which
belong in a shared process owning hardware I/O and timing for multiple local
Devices. Compare this with the app-only capture path for latency, failure
recovery, installation, signing, updates and redistribution. Start with macOS.
The driver and shared process remain design options. Neither is installed
by the current Mac build.

## Long term — formalize the communication protocols

Before extracting a library, agree on two observable outcomes in the
[communication draft](COMMUNICATION.md#what-newest-means-today).

- What should two receivers return when the same author sends different
  values at the same revision in opposite orders?
- What should a caller receive when some replies arrive and a return path
  breaks? Specify the partial result and stopping reason.

Compare brute and optimized gossip for eligible records under the same
delivery assumptions. Test request completion separately. Keep repository extraction
and changes to authentication pending that review.

## Later — nonblocking work

- Revisit [playback loss during departures](PROGRESS.md#safe-departures-diagnostic--2026-12-14)
  when useful. Listener 9 added 438,528 missing frames. Correlate the first
  increase with route, clock, queue and Response time changes.
- Keep the [Erlang conventions](DESIGN.md#erlang-coding-conventions).
  Full Dialyzer coverage remains open. Profiling (step 7) stays deferred.

### Network and transport

- Compare failed phone-to-ThinkPad ICE checks with the working Mac route.
  Collect Windows logs and CLI state, then compare school Wi-Fi and a
  hotspot when available. Check address and gateway changes during handover.
- Verify direct-first TURN fallback with a real relay and review port capacity.
  Audit ordinary control sends that still use Reception. The
  [join-only Reception proposal](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented)
  awaits review.
- Use the next large-session profiling run to compare monitor traffic and CPU
  at 128 Devices before considering changes to cryptography.

### Platform and audio

- Validate locked-phone broadcast recovery, hardware interruptions, speaker
  timing and failure traces against audible glitches. Photos playback worked
  on the iPhone and Mac. Music silence during broadcast remains unexplained.
- Test the optional iOS extension engine host with app playback, broadcast
  transitions, backgrounding and return to app playback. Check memory use
  and controller recovery. The Xcode switch remains off by default.
- Check remote and mixed-version relay behaviour, Windows and Linux null
  output, iOS and Windows runtime recovery, and minimum OS compatibility.
- Measure packet waiting and 20 ms batching on phones, Linux and Windows.
  Measure battery use directly before claiming savings.

### Tooling and deferred decisions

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
