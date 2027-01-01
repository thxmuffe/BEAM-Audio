# Audio engine design

Owner decisions 2026-11-20. This engine is the only audio implementation; the
earlier GStreamer path and its experiments were removed on 2026-11-20. Current work is in the [plan](PLAN.md).

## Principle

Erlang is the network and control layer: it decides everything. The C++ engine
is a slave that executes Erlang's instructions on audio and packets. No audio
sample or encoded packet passes through Erlang; no decision is made in C++.

```
UI (Swift / web)            commands and state only
        │
Erlang/OTP (src/Swarm/)
  trust, keys, peers, routes, network changes, Session clock,
  stream setup, supervision, crash reporting to chat
        │  control protocol (length-prefixed messages)
        ▼
C++ engine (src/Audio/native/audio_engine)            one codebase, all platforms
  UDP sockets · SRTP · FLAC · NACK/RTX · RTCP sender reports ·
  timestamp ring buffer · clock mapping · one resampling stage at the player ·
  mixing · DSP · counters
        │  two C functions, in-process
        ▼
Platform adapter (src/Audio/native/audio_engine/adapters/<platform>)
  permissions, audio session, device callbacks, system capture
        │
OS audio (Core Audio, WASAPI, AAudio/Oboe, planned ALSA)
```

## What does what

### Erlang: decides

- **Network setup.** Decides who connects to whom: one ICE connection per
  sender–receiver pair, which it names and opens in the engine, configures
  (STUN and TURN hostnames supplied by `ba_stream_ice`, resolved on libjuice's
  resolver thread)
  and whose descriptions it carries in two signed messages sent directly
  between the two Devices, the listener's `listen:<source>` and the
  publisher's `stream:<source>`
  (ba_stream_format, candidates in compact form). ICE itself (candidates, checks, path
  choice, NAT traversal, relay) runs in libjuice in the engine.
- **Network change.** Notices new addresses (a 2 s check, and at once on the
  iPhone's path notifications) and starts a new connection (ICE restart).
  Tunnels (point-to-point interfaces: VPNs, Xcode's link to a paired iPhone)
  are not counted: they come and go on their own, and a path through one that
  dies is caught by ICE consent checks (4–6 s). The
  sender follows. Streams are identified by SSRC and SRTP key, so playback
  continues from the same buffer.
- **Keys.** Every Session message is sealed for the Session. The sender
  generates the SRTP key and salt. Each side includes an ephemeral X25519 public
  key in its signed stream setup. Erlang uses ECDH and HKDF-SHA256 to derive a
  wrapping key for delivering the media key to the intended receiver.
- **Clock.** Owns the Session clock and sends the mapping
  `session_ns = host_ns × (1 + ppm) + offset`, refreshed periodically.
- **Stream timing (2026-11-28).** A stream keeps its capture device's own
  sample rate (any standard FLAC rate, 8–192 kHz); the sender never converts
  samples. It follows its device clock on the Session timeline as a line from
  stream position to Session time, and sends that line in standard RTCP sender
  reports over SRTCP on the media connection (every 250 ms, at once after a
  route or timeline change). Each frame plays one Response time after the
  time its sender's line gives it. The player resamples once, from the
  stream's rate on the Session clock to its output device. Erlang distributes
  the playback delay; it carries no per-stream anchor.
- **Late joins.** The publisher's signed `stream:` answer includes the native sender's 48-bit
  `packet_index` and a recent stream `position`. A fresh receiver chooses the
  nearest extended index for its first packet and seeds libsrtp's rollover
  counter before authentication, and places 32-bit RTP timestamps near that
  position. This preserves ongoing streams after sequence and timestamp wrap
  without resetting an established receiver's replay state. Packets that
  arrive before the first sender report are dropped (`unmapped`). The offer
  advertises `engine_flac_srtp_v3`; update every Device together.
- **Lifecycle.** One Device process owns the native connection. Session controllers attach on demand.
  Commands: `start_speaker`, `stop_speaker`, `start_capture` / `stop_capture`
  (system audio, microphone; several at once), `connect`, `remote`,
  `disconnect`, `route`, `clock_map`, `session_volume`, `volume`, `delay`, `status`.
- `levels` returns one current peak/RMS snapshot per physical audio path:
  `microphone` at the input callback, `broadcast` at the encoded system-audio
  source, and `speaker` on this Session's mix before the Device combines Sessions.
  All use dBFS. No entry is returned when the path has no fresh measurement.
  The OTP audio observer makes one read for all paths and caches it for the
  local Device snapshot. Engine commands and level snapshots use the same
  control connection; PCM remains in the native engine.
- Levels are never gossiped. Other Devices see a Device's meters only in its
  graph report, when they collect a graph (the UI graph, the CLI Monitor).

- **Crashes.** A native process failure affects every attached Session. Controllers
  report the failure to Session chat and restart on demand.

### C++ engine: executes

| Part | Library | Ours |
| --- | --- | --- |
| UDP sockets, batched receive | OS sockets (`recvmmsg` where available) | socket loop |
| Encryption | **libsrtp** | — |
| Codec | **libFLAC** (lossless, owner choice for development) | — |
| Connectivity | **libjuice** (MPL-2.0): ICE, STUN, TURN | thin wrapper (`ice.*`) |
| Packet recovery | — | NACK and resend from history (`recovery.*`, ~80 lines) |
| Buffer | — | ring buffer indexed by RTP timestamp; a late or missing slot fades to silence and resumes in sync |
| Timing | — | sender: capture host times against its line → line slope (servo), a hole (5 ms) leaves missing blocks, an overlap drops repeated frames, a large error (20 ms) starts a new line; RTCP sender reports carry the line. Player: each sample's play time against the callback's hardware host time → resampler ratio, large error (20 ms) or a hole in the device timeline (5 ms) → re-position once |
| Resampling | **libsamplerate** (variable ratio), at the player only | — |
| Mixing | — | sum with gains |
| Crash traces | **cpptrace** (MIT) | crash handler |

Real-time rule: the audio callback and the packet loop never allocate, lock or
throw. Setup and control code is ordinary C++17.

A fixed playback delay on a shared clock makes adaptive jitter buffering
unnecessary: packets go to the slot their timestamp names, playback reads by time.

Drift and discontinuity are different (2026-11-27). Clock drift is slow: a
sender follows it in its line's slope and a player slews through its resampler
(each at most 1000 ppm). A callback whose host time does not continue where the
previous one ended by more than 5 ms (`GapNs`) is a hole or overlap in the
device's timeline, such as Windows reconfiguring its audio engine when another
output starts: the sender leaves the hole as missing blocks or drops the
repeated frames, keeping its line, and a speaker re-positions at once instead
of slewing up to 20 ms over 20 s. Each counts as a `jump`.

Every change in what plays goes through the mixer as a fade, never a cut
(owner 2026-11-29; `FadeSeconds`, 20 ms). A re-position forward (a shorter
Response time, a skipped stretch) crossfades from the old position to the new
one, equal power, for a tenth of the skip, at least 20 ms and at most 100 ms.
A short skip keeps a short fade, because two nearly equal signals would comb.
A re-position back by more than the fade (a longer Response time) never plays
audio twice: the old position fades out, the speaker waits silent until the
timeline reaches where it stopped, and fades in there. A stream fades in when
it starts and out before it is stopped or replaced; the engine removes it once
silent, after at most 300 ms. Gain changes (play/pause) ramp, and so does
the mixer's share of full scale when a stream joins or leaves.

The mix's level (`mixer/mix.h`, owner 2026-12-21): each of N streams gets an
equal-power share, 1/sqrt(N), not 1/N. Streams with different content, or
the same content a few milliseconds apart, add by power, so the speaker keeps
one stream's loudness as broadcasts join or leave. Where streams do add in
phase (the same content sample-aligned, the bass), a peak limiter takes the
place of a hard clip: it pulls the gain down at once to hold every sample at
-1 dBFS and lets go over 100 ms; below that it does nothing. The speaker's
`levels` report the share (`mix_gain_cdb`) and the limiter's deepest cut
since the last read (`limit_cdb`, 0 when it never acted). `levels` also tell the
output's volume knob (`volume_pct`, `muted`) and, where the OS gives it, its gain
(`volume_cdb`); the OS applies it after the speaker meter. They also describe the
output in use (`output`: name, kind and, on Windows, its effects) and its delay.
A `virtual` output gives only the percentage, since its driver may not follow the
knob. About once a second the reply has the machine's load and the engine's media
bytes (`machine`, read in `adapters/shared/machine_load.h`), for the Device's own history.

`audio_streams` includes each received stream's `volume` (0–1) so a
source-volume jump can be distinguished from output routing or mixer gain.

Packets stay 192 frames (4 ms at 48 kHz). Longer packets would cut header
overhead, but a 24-bit stereo FLAC block that does not compress (noise) is
nearly raw: 192 frames is about 1.2 kB with headers, at the limit of a safe
datagram size through TURN and tunnels. Larger fixed blocks would fragment.

### Platform adapter: owns the OS

Permissions, audio session (iOS `AVAudioSession`, interruptions, route changes,
background), opening the device and running its real-time callback, and
platform-specific sources (Mac process tap, Windows loopback). Swift may manage
the session; real-time callbacks are C/Objective-C++. The adapter calls the
engine in-process:

```cpp
void ba_engine_render(float *out, uint32_t frames, uint64_t host_time_ns);
void ba_engine_capture(const float *in, uint32_t frames, uint64_t host_time_ns);
```

The host timestamp comes from the OS callback (Core Audio `mHostTime`, WASAPI
`IAudioClock`, AAudio timestamps), which is why device I/O stays native rather
than behind a portable audio library.

| Platform | Device API | Adapter language |
| --- | --- | --- |
| macOS | Core Audio (AudioUnit, process tap) | Objective-C++ |
| iOS | Core Audio (AudioUnit), `AVAudioSession` | Objective-C++ + Swift |
| Windows | WASAPI (incl. loopback) | C++ |
| Android | AAudio | C++ + Kotlin |
| Linux | Null today, ALSA proposed for headless hardware | C++ |

## Source layout (`src/Audio/native/audio_engine/`)

| File | Role |
| --- | --- |
| `engine/engine.h` | startup via `run` or `serve_loopback` |
| `adapters/adapter.h` | `Adapter` interface and real-time callbacks |
| `diagnostics/crash.h` | crash handlers and command history |
| `engine/engine.cpp` | Session lifetime and real-time callbacks |
| `engine/device.h`, `engine/session.h` | Device and per-Session state |
| `engine/inputs.cpp`, `speaker/output.cpp` | input and speaker lifecycle |
| `bridge/control.cpp`, `bridge/commands.cpp` | Erlang control connection and command dispatch |
| `transport/packet_loop.cpp`, `transport/routes.cpp` | packet thread and route changes |
| `diagnostics/levels.cpp` | levels and runtime statistics |
| `measurement/measure.cpp` | measurement callbacks |
| `transport/receiver.*` | receive: SRTP, duplicate detection, sender reports and packet recovery |
| `playback/playback.*` | local output: FLAC decoding, sample ring, scheduling and resampling |
| `transport/sender.*` | send: capture ring, line on Session time, FLAC encode, SRTP send, sender reports |
| `clock/session_clock.h` | host clock to Session time |
| `clock/clock_probe.h` | clock offset and rate against a stream's sender |
| `timing/stream_timeline.h` | stream position to Session time and back |
| `timing/rate_correction.h` | the servo and its re-position limits |
| `diagnostics/timing_error.h` | timing error summary |
| `transport/net.*` | packet formats: SRTP sessions, RTP header |
| `transport/ice.*` | connectivity: ICE connections (libjuice), events to Erlang, inbound queue |
| `transport/recovery.*` | lost-packet recovery: loss tracking, NACK, resend history |
| `bridge/term.*` | Erlang external term format via OTP's `ei` |
| `diagnostics/crash.cpp` | crash reports (cpptrace) |

The macOS adapter is `src/Audio/native/audio_engine/adapters/macOS/adapter.mm`; the Erlang owner
is `src/Audio/engine/ba_audio_engine.erl`. Build with
`scripts/platforms/macOS/build-engine.sh` (pinned libraries via
`prepare-engine-deps.py`).

With the core and engine built, `escript tests/Audio/macOS/audio-engine-sync.escript --routing`
runs the synth's tone through two local ICE connections between two engine processes.
It checks that real duplicate observations lead Erlang to hold a route, that
packets continue on one route, and that the held connection can resume without
reconnecting. The test drives the sender's routes locally; neighbour forwarding
and addressed Session control are outside this test.

The macOS, iOS and Windows adapters are implemented
(`adapters/Windows/adapter.cpp`: WASAPI shared mode, event driven, stereo
float32 at the device rate with WASAPI converting the channel layout; output
time from `IAudioClock`, capture time from each packet's QPC position). Windows
system capture defaults to WASAPI process loopback and does not require
VB-CABLE. One lightweight host per Windows logon session launches each
Device's native engine as a separate process; process loopback excludes that
shared process tree without merging engine state. The host starts on demand,
uses a same-user protected named pipe, and exits after five idle seconds. It is
not an installed Windows service. Different Devices in one Windows logon
session share the host but retain their separate engine processes; each
Device's engine continues to serve its BEAM Sessions as before. The legacy
cable route remains available with
`beamaudio config set windows_system_capture cable`; restart the Device to
apply it. This does not change Windows playback routing. Audible music capture
has been confirmed on one Windows Device with VB-CABLE disabled; the shared
process-tree isolation still needs multi-Device verification. The existing
Session receive buffer plays the source locally at the same Response time as
other listeners.
Android runs the engine inside the app's process like iOS (`adapters/Android/adapter.cpp`,
`AudioEngine.kt`), with Erlang on a socket file (`BA_AUDIO_ENGINE_SOCKET`). It plays and
records the microphone, also for calibration, on the output in use; it captures no system audio.
Presentation times follow AAudio's timestamps. A real phone's have not been measured.
A Linux hardware-audio backend is not implemented. `adapters/Linux/adapter.cpp` is a
no-sound-device adapter for lab VMs: output is rendered on a timer and discarded, it has no
capture of its own (the synth feeds the engine's local input), and ICE, SRTP, clock and meters run as everywhere else. Build it with
`scripts/platforms/Linux/build-engine.sh` (used by the Azure lab; no new Linux build was run during cleanup).

## Linux speaker plan

**Hold until the first hardware order and confirmed parts list.** No Linux
hardware audio or multichannel playback changes have been made. The design
assumes a dedicated computer, one multichannel DAC and a separate microphone.
Confirm the board revision, OS, kernel driver, clock arrangement and physical
connectors before selecting formats, buffer sizes or channel assignments.

### 1. Prove the hardware before writing the adapter

Start with [ALSA libasound](https://www.alsa-project.org/alsa-doc/alsa-lib/pcm.html)
and alsa-utils. Direct hardware PCM gives the dedicated service control over
the device, frame layout and queue without a desktop session. Revisit
[PipeWire](https://docs.pipewire.org/page_streams.html) if another application
must share the hardware or we need system audio capture. First scope is
speaker playback and microphone capture only.

On the actual image, inspect aplay -l and arecord -l and dump hardware
parameters for each PCM. Verify simultaneous playback and recording under
the service account after cold boot. Use speaker-test at low level with
amplifiers initially disconnected to map each channel to its jack. Check
the microphone recording independently. Require one synchronous playback
PCM for all intended channels. If the driver exposes only pairs, stop and
review the driver or DAC before building around separate clocks.

### 2. Duplex I/O and timing

Keep ALSA in adapters/Linux. Reuse the Device engine and hardware leases
across Sessions. Open the selected playback PCM once at its actual width.
Start with a known signal on one channel and silence on the rest. Open mic
capture independently, including capture-only operation. Feed the existing
native recording, measurement and broadcast paths. Preserve explicit null
output for labs. Report busy, missing and unsupported devices visibly.
Replace ba_calibration_player's Linux exclusion with actual playback
capability, keeping Inspectors and null sinks excluded.

Use [ALSA status timestamps and queue depths](https://docs.kernel.org/sound/designs/timestamping.html)
to estimate the first frame's presentation or acquisition time on the
engine host clock. Track frame positions and rates separately for DAC and
USB mic. Reuse native clock mapping and rate correction. Check timestamp
quality against loopback and measure drift over a long recording. On an
underrun, overrun or reconnect, invalidate affected measurements, re-anchor
timing and report the gap. Never use callback arrival as acoustic time.

### 3. One interface, independently timed speakers

The normal render contract in adapters/adapter.h assumes stereo. Make the
physical buffer width explicit while preserving existing stereo callers.
Keep routing in the shared native mixer. Map source channels to selected
outputs explicitly, initially duplicating a test signal only on request.
Do not require a new network format, one Session per speaker or 3D rendering.

Identify each speaker by stable interface ID and physical channel within
that interface. Keep the room label separate. Verify the mapping on reopen.
If identity or wiring changes, require confirmation before reusing corrections.
Extend ba_session_alignment from one active output delay to simultaneous
channel values per Session invitation. Preserve existing single-output
settings and Device-wide /offset. Store manual channel trims separately
from measured alignment. Keep the hardware correction counted once.

For each Session, schedule the earliest required channel within available
Response time and delay the others relative to it in preallocated native
buffers before mixing Sessions. For example, a path arriving 3 ms later
must launch 3 ms earlier than its neighbour. At 48 kHz that difference is
144 frames. Preserve the common Session target across Devices. Report
insufficient lead time instead of silently shifting the box. Apply a set
of corrections together at a frame boundary with a short transition.
Erlang sends settings and receives bounded diagnostics only.

### 4. Acceptance before scaling

Verify channel isolation, mute and delay sign with a known impulse and
a simultaneous reference. Record the residual for every path and repeat
after rejoin and reboot. Test two Sessions with different corrections,
unchanged stereo clients, capture during playback, missing mic, hot unplug,
and sustained duplex operation with clock drift and xrun counts reported.
Use the public CLI for system checks. Verify acoustic arrival separately
from electrical loopback. Keep group solving and room policy in the product.

## Windows audio and hosting plan

1. Validate default process-loopback capture on supported Windows versions,
   especially timing, self-capture, default-output changes and multiple local
   Devices. The host keeps separate engine processes in one excluded process
   tree. Audible capture has been confirmed on one Device; multi-Device
   self-capture and timing remain unverified.
2. The per-logon-session user-mode host and shared exclusion root are
   implemented. Session policy, identity and signaling stay in Erlang; the
   host does not require service installation or administrator privileges.
3. If a future boot-starting Windows service is needed, keep WASAPI in a
   per-logon-session audio agent and have the service broker authenticated IPC;
   a Session 0 service must not own the interactive audio engine.
4. Retire the legacy VB-CABLE fallback only after multi-Device tests pass.
   Build a Windows audio driver only if Beam must expose virtual endpoints to
   other applications.

## Hosting and the control protocol

`ba_audio_device` is one per VM and opens one connection for the Sessions of all
its Devices. The computer's speaker choice is saved by the default
Device (not at all in a VM without one); each Device's output correction and
alignment apply to its own contexts; and volume keys reach only the
Device attached longest. It
adds a fresh integer `context` to each controller's commands. Native `hello`
opens the context. Every reply, ICE event, capture event, recovery report
and snapshot carries the same context. Only hardware notifications go to
all controllers. The owner discards events for departed controllers and
sends `close_context` when one leaves while others remain. Closing the
connection releases everything. Rebuild both sides together.

Each context owns its clock map, packet worker, ICE connections, senders,
receivers and Response time per stream. The callback visits the active contexts
(at most 1024, so memory or CPU runs out first) without locking. Shared hardware capture feeds only subscribed
rings. Synth inputs stay private. Each Session renders against its own clock
before the final Device mix and limiter. Local acoustic measurement requires
exclusive access with only one audio context attached.

The Session controller publishes its connection snapshots in the Session's
scoped ETS view. Standalone engines (`ba_audio_engine:start_link/1`) instead
send snapshots to their explicit owner through the existing engine-event
channel; they create no shared Session statistics table. Multiple standalone
engines can therefore coexist without colliding over a global ETS name.

- **Where the OS allows child processes** (macOS, Windows, Linux): the engine is
  an executable started with `open_port({spawn_executable, …}, [{packet, 4},
  exit_status, binary, hide])`, following the OTP interoperability guide: messages
  are `term_to_binary` maps decoded with OTP's `ei`, raw `read(0)`/`write(1)`
  (Windows: `_read`/`_write` on binary-mode descriptors; never C stdio on the
  protocol channel), diagnostics on stderr, exit on stdin EOF. An engine crash is an `exit_status` to the Device owner. It notifies the attached controllers,
  which stop. The next audio request opens a new connection. OTP recommends external ports over NIFs or
  linked-in drivers because a native fault there takes down the whole VM.
- **iOS** cannot spawn processes, so the engine runs in-process on its own
  thread with the same message protocol. A crash there ends the app; the crash
  report is written to a file and posted to chat on the next launch.
- **Windows shutdown.** The AVOIN launcher owns a non-inherited Job Object
  with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`; the runtime joins it at creation,
  and its descendants inherit membership. Runtime exit closes the job before
  any error dialog; launcher termination also closes it through the OS. Thus
  leftover helpers cannot outlive the app. Independently, the engine receives
  the actual BEAM PID (`--parent-pid`) and watches a retained process handle,
  including CLI launches. Parent death or detected stdin EOF allows two seconds
  for normal cleanup, then terminates a stuck engine. Parent-death detection is
  independent of the audio/control thread; the EOF deadline starts when the
  control reader observes disconnection. Check with
  `python tests/Windows/process-lifetime.py` from AVOIN with this checkout
  as its sibling or selected by `BEAM_AUDIO_ROOT`.
- Messages are small maps (commands, events, bounded counters). Never audio.
  Every command carries an `id`; the reply is `#{event := <<"ok">> | <<"error">>,
  id, op, ...}`. Unsolicited events (e.g. `capture_started` with the stream
  rate) go to the owner as `{ba_audio_engine, Pid, Event}`.

## Crash reporting

- The engine installs handlers for fatal signals and `std::terminate` (Windows
  unhandled exceptions with the Windows adapter). Each writes a report: reason,
  symbolized stack trace with file:line (cpptrace, template arguments pruned),
  and the last eight commands with SRTP keys redacted. Symbolizing inside a
  signal handler is best effort.
- The report goes to stderr of the port (desktop) and to a crash file in the
  Device's data directory (all platforms).
- Erlang's engine owner reads the report on exit and posts it **in full** to
  Session chat. The existing crash notice deliberately strips detail; during
  development native crash reports are an owner-approved exception, to be
  hidden later.

## Chat to a file for live tests

Devices that share an engine (one VM) send one report per Session, saying how many
Devices there it served. An engine that was asked to stop (exit status 129, 130 or
143, as when a computer shuts down) is a debug entry, not a Chat message.

Read crash reports in Session chat. The CLI monitor does not archive chat.

## Requirements and how they are met

| Requirement | How |
| --- | --- |
| All platforms | one C++ engine; small native adapter per platform |
| Wi-Fi ↔ mobile data | ICE restart on address change; mobile-data failure under investigation, detailed ICE checks needed before deciding whether TURN is necessary |
| Fast networks | one packet thread, batched receive, lock-free handoff to the callback; no Erlang in the packet path |
| Our choice of parts | codec, encryption, recovery, resampler and DSP sit behind internal function boundaries; no plugin system until needed |
| Visible failures | let it crash, full trace in Session chat |

## Measurement cpp helper

`measurement/measure.h` is the engine's own debug probe, separate from the official
Device measurements (`swarm_measurements`, Erlang). Platform sources call
`ba_measure_buffer/pcm/dropped`; the helper keeps counters only (buffers and
frames per kind, peak, non-zero samples, dropped buffers). The engine report
carries them as `audio.measure`, so a `beamaudio measure` run with the `audio`
source records them. The iOS broadcast extension feeds it what ReplayKit
delivers, to tell "no audio buffers" from "buffers of silence". Audio payloads
never leave native code.

The counters are plain integers updated with atomic builtins so they can live in
shared memory. The iPhone engine runs in the app while ReplayKit delivers to the
extension (`BA_BROADCAST_ENGINE = 0`), so the counters sit in the `feed` block
of the shared ring (`ba_system_audio_ring.h`, ring version 2): the extension
writes and resets them at broadcast start, the app's engine reads and reports
them. With the engine hosted in the extension they stay in its own process.

## iPhone: the Music app is silent in a system broadcast

Measured 2026-12-12 with the feed counters in the iPhone's 15-second chat
status (`Feed: app N buf, Z/S non-zero, ...`). With the Music app playing a
local, synced, non-DRM file, ReplayKit delivered app-audio buffers at the normal
rate (none dropped or failed to convert) but every sample was zero (`Z` stayed
0). Playing a self-recorded video in Photos in the same build made `Z` rise and
the Mac played it. The capture, ring, engine and stream paths are therefore
working; iOS gives the broadcast extension silence for the Music app, and the
app cannot change that.

Options, none implemented: capture other apps' audio (only Photos is confirmed
to work); capture the phone's speaker with the microphone (any app, but low
quality and echo-prone, so not a real broadcast); play files inside AVOIN
itself, which bypasses ReplayKit. To check any app, broadcast it for 30 seconds
and read `Z` in the `Feed:` line: zero with growing `app` buffers means the
source is silent to ReplayKit.
