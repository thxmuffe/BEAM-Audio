# Audio stream control and native audio

**One transport: FLAC over SRTP in BEAM Audio's own engine (owner decision
2026-11-20).** Erlang decides (peers, keys, Session clock, stream setup) and
supervises; the C++ engine carries and processes the audio. No audio passes
through Erlang. The design is in [AUDIO_ENGINE.md](../../docs/AUDIO_ENGINE.md).

Erlang decides (`src/audio/streams/`, `audio_engine/` and `monitoring/`),
`core/` executes and `platforms/` connect to the OS. This folder holds native code only.

| Where | What |
| --- | --- |
| `core/` | the C++ engine: speaker, capture, ICE, recovery, timing, control terms, crash reports |
| `platforms/macOS/` | `engine_shell.mm` (Core Audio output, system tap, microphone, test tone) |
| `platforms/iOS/` | `engine_shell.mm` (RemoteIO output and microphone, in-process engine); `IOSAudioSession.swift` (shared audio session) |
| `platforms/Linux/` | null output, native tone capture and monotonic host clock for lab VMs |
| `platforms/Windows/` | `engine_shell.cpp` (WASAPI output and microphone, process-loopback system audio, test tone) |

Platforms today: Mac, iPhone and Windows each send system audio and microphone
and play. iPhone system audio comes from a system broadcast the person starts;
Windows system audio is every process except the engine itself (process loopback).

## Running and testing

The port engine accepts `--output null` for a clocked 48 kHz stereo sink shared
with Linux lab VMs. It calls the normal render callback every 10 ms and discards
its output without opening an OS audio device. ICE/SRTP, decoding, buffering,
resampling, mixing and meters remain active. `hello.output_backend` confirms
`null` or `device`. This measures software rendering, not hardware speaker timing.

Erlang selects it with runtime setting `audio_output => null`, or standalone
`ba_audio_engine:start_link(#{output => null})`. Session-load regressions use
this with native tone capture by default. If an old binary cannot confirm null
output, startup fails before opening speakers; rebuild the native engine.
`escript tests/macOS/audio-engine-sync.escript --null-output-check` checks
transport, decoded tone levels and output stop/restart without speaker hardware.

- Build: `scripts/platforms/macOS/build-engine.sh` (also run by `./build.sh`);
  iOS: `scripts/platforms/iOS/build-engine.sh device`, run by the app's
  runtime preparation; Windows: `python scripts/platforms/Windows/build-engine.py`. Libraries come from pinned sources via
  `scripts/platforms/prepare-engine-deps.py`.
- Measure: `escript tests/macOS/audio-engine-sync.escript [--audible]
  [--source system] [--seconds N]` runs a sender and two receivers on one Mac or PC
  and reports each engine's scheduling error. It uses null output by default;
  `--audible` explicitly selects the physical output adapter. This is software scheduling
  evidence, not physical speaker timing.
- Two CLI Devices: see the [CLI README](../../src/cli/README.md).
- Backup recovery: `python3 tests/control/audio-backup-integration.py` starts
  four real Devices through `beamaudio`: one ON AIR and three listeners, at a
  fixed 200 ms Response time. It asserts arrival cadence, then drops primary
  RTP only at one listener for 50, 500 and 5000 ms, checks backup-history
  delivery within 200 ms, and asserts no additional missing frames, late
  packets or playback jumps at any listener. A separate sustained case requires
  a different Device to become primary within 4 s of a 5 s block, remain
  primary after restoration, and preserve playback. `--primary-switch-only`
  selects that case after baseline; `--baseline-only` omits faults. The
  test observes production routing rather than forcing route changes.
  The existing `audio-engine-sync.escript --forwarding` delegates to this test.
  Native timing measures software recovery; physical speaker continuity remains
  a listening/measurement question.
- Recovery trigger: `audio_recovery_fraction` in the Device's runtime config
  defaults to `0.2`. It is read when the engine starts; no UI control is added.
  After 16 original-packet intervals, the preferred gap threshold is the
  greater of `Response time * fraction` and `packet duration + 4 * jitter`.
  Thus 200 ms normally waits 40 ms, and 5000 ms waits 1000 ms. Native guards
  shorten that wait when the earliest missing audio's playback deadline,
  output lead, repair estimate or bounded history cannot accommodate it.
  The threshold is measured from the last original arrival, so elapsed time
  from the first dropped packet to recovery can be shorter than the threshold.
  `audio_streams.arrival` exposes both `recovery_fraction` and the effective
  `overdue_after_ms`. Packets not yet expected to exist are never inferred.
- Primary health: continuous-primary promotion requires persistent original
  silence (twice the preferred/history-bounded trigger, at least two packet
  durations). A short playback budget alone does not declare a healthy input
  stalled. The native engine notifies Erlang; existing resume/hold commands
  choose another input and `input_source` confirms original-packet delivery.
  Repairs do not refresh primary-original progress. Recovery requests remain
  primary-first with the existing RTT-timed retry rounds, 16-request limit and
  playback-deadline guard. The 2 ms packet-loop wait is unchanged. Normal gaps
  can track up to the existing 256 pending sequences, sending at most 64 per
  NACK, so long-threshold catch-up is not silently limited to 64 sequences.
- Trace diagnostics: bounded atomic native counters capture missing frames,
  late/unmapped/early/invalid packets, authentication and decode failures,
  suspected gaps, recovery requests/receipts, expired budgets, attempt/queue
  limits, unavailable history, source changes/stalls, timing steps,
  playback repositioning, callback gaps, capture overruns/discontinuities,
  oversized packets, send failures and resampler failures. Native reporting
  maps incident timestamps to Session microseconds, with stream ID, position
  (sample position or sequence depending on the reason), count and detail.
  Receipt of a repaired packet is not proof that it was timely; late delivery
  and missing playback remain separate events.
  Erlang adds clock step/slew, control failures and expected lifecycle changes,
  scheduler/GC stalls, suspected stalled engine reports/output/capture progress,
  and resume notices. iOS route/interruption/activation/resume hooks are also
  instrumented but have not been built or tested on a phone in this change.
  Observations and suspicions are labelled; these are not automatic causal
  diagnoses of everything audible. No audio callback formats text or sends
  network messages. Chat coalesces repeated summaries with bounded queues;
  queue overflow is itself reported. Native cumulative counts remain queryable.
  Trace records are signed Session gossip and appear under the existing chat
  debug toggle on updated participants. Details are in the CLI README.
- Independent providers: `feed` signalling now carries an upstream Device path
  (origin first, provider last, at most eight unique IDs). Erlang advertises the
  native-confirmed source path, excludes providers whose path includes this
  receiver, and withdraws held paths which become dependent. Available direct
  origins are preferred; confirmed independent relays remain usable. Updates
  follow path changes, with no new periodic path broadcast. This is declared
  routing metadata, not proof of physically disjoint network links. Updated
  relays are required; older relays without paths are not eligible. Direct
  origins can still be identified without a path field. Other platform and
  mixed-version operation remain unqualified.
- Crashes: the engine's report (stack trace, last commands, keys redacted) is
  posted to Session chat; `beamaudio monitor` appends chat to
  `builds/live/chat.log`.

Mac ON AIR uses a Core Audio process tap that excludes every running engine
process, so received audio is not captured again. The first capture asks for
macOS's System Audio Recording permission.

ICE server hostnames from `direct_stun_urls` and `turn_servers` are passed
to libjuice, which resolves them on its resolver thread. Do not pre-resolve and
keep only one address family. Candidate descriptions are signalled as soon as
host candidates are available, then updated as more candidates arrive. The same
ICE credentials update the existing connection; changed credentials create a
replacement. Remote gathering is marked complete only on `a=end-of-candidates`.
An unresponsive STUN server therefore does not delay a usable direct route.
`escript tests/macOS/ice-gathering.escript` checks this against a silent local
STUN socket, without audio hardware. `BA_ICE_DEBUG=1` enables libjuice connectivity
checks on stderr; the Session chat log contains notices, not these detailed
checks. Failed ICE workers terminate so subscriptions can retry. Mobile playback
was heard after an ON AIR restart; no TURN was needed for that test.

Signed stream setup includes the native sender's 48-bit `packet_index`. A new
receiver uses it to seed libsrtp's rollover counter before authentication, allowing
late joins after the 16-bit RTP sequence wraps. Existing receivers keep replay
protection. Run `python3 tests/transport/srtp-rejoin.py` from the core root on
macOS with the pinned libsrtp build present. This latest fix still needs app
rebuilds and a real Wi-Fi/mobile handover test after more than 262 seconds.

## Links

Build commands belong in [BUILDING](../../docs/BUILDING.md). Product permission
and launch instructions are in [macOS](../../../OpenSound/docs/MACOS_APP.md),
[iOS](../../../OpenSound/docs/iOS/README.md) and
[Windows](../../../OpenSound/docs/Windows/README.md).

Current contracts: [audio](../../docs/DESIGN.md),
[audio engine](../../docs/AUDIO_ENGINE.md),
[time](../../docs/DESIGN.md).
See [current limits](../../docs/PROGRESS.md).

The Device's supervised `ba_audio_observer` samples existing audio/clock state
without starting capture/playback. Its cache feeds both local UI and signed
remote monitoring. Private metrics and meter/analysis options follow the Device's
Inspect consent, independently of calibration. Inspect also gates bounded runtime
log reads through signed Session control; USB is unnecessary when control is reachable.
The native speaker mixer reports its most recent block's normalization gain
through the same observation. The CLI labels it `mix gain` in dB.
See the CLI README for controls, field meanings and privacy/validation limits.

Experimental track requests use the macOS shell's Music adapter. It checks
that Music is actively using the output being captured and that it has a
finite, non-URL track playing. macOS may request Automation permission.
The command result can include the track title, which the runtime sends
only to the Device that requested the change.
