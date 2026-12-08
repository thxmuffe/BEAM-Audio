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
- Forwarding experiment: `escript tests/macOS/audio-engine-sync.escript
  --forwarding` configures a local four-engine diamond and checks duplicate
  routing, standby resumption and source-clock measurement. The test sets
  routes directly; it checks native forwarding between Devices, separately
  from the runtime choosing which neighbours receive audio.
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

Current contracts: [streams](../../docs/SESSION_STREAMS.md),
[audio engine](../../docs/AUDIO_ENGINE.md),
[clock](../../docs/SESSION_TIME.md), [architecture](../../docs/ARCHITECTURE.md).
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
