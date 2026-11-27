# Current plan

Rewritten 2026-11-27. Completed work and validation limits are in
[PROGRESS.md](PROGRESS.md); the earlier plan, including the GStreamer-era
history and the 2026-11-21 on-device checklists, is in git history.

## Where we are (owner 2026-11-27)

- **Phase 1, connect all Devices: done.**
- **Phase 2, many-to-many audio: done.** Mac app, Mac web and iPhone stream to
  each other and sound good; the iPhone goes ON AIR through the system
  broadcast. The owner treats the 2026-11-21 checks (track requests, playback
  gossip, Automatic Response time, level meters, mix gain, Wi-Fi off/on) as
  covered by phase 2; remaining problems are listed under Known issues.
- **Windows audio: implemented 2026-11-27, owner test next.** Same engine,
  WASAPI shell. See PROGRESS.md for what was measured on the PC.

## Now

1. **Owner test: Windows ↔ iPhone.** Rebuild OpenSound on Windows (Build.cmd)
   and the iPhone app (the shared engine changed: discontinuity rule, packet
   thread wake). Check: Windows plays the iPhone's broadcast; Windows ON AIR
   (system audio) plays on the iPhone and is not echoed back; Windows
   microphone; speaker off/on; Wi-Fi reconnect on the PC. Report audible
   problems and keep `builds/live/chat.log` if the engine crashes.
2. **Owner check: page zoom.** On iPhone, the Mac app and Windows: pinch,
   Ctrl/⌘ + wheel and Ctrl/⌘ + plus/minus/0 zoom only the page; the top
   controls and bottom row stay put; double tap does nothing.

## Next

1. **Fast Wi-Fi ↔ mobile data handover (immediate goal, build next).** Today
   audio returns about 15 s after the iPhone leaves Wi-Fi (PROGRESS 2026-11-21);
   the replacement-attempt fix since then is not re-measured. Design,
   make-before-break, using what the engine already has:
   - *Detect at once.* OS path notifications on every platform (iOS/macOS
     `NWPathMonitor`, Windows `NotifyIpInterfaceChange`) instead of the 2 s
     address poll. A vanished local address marks the connections bound to it
     dead immediately; do not wait for ICE consent to time out.
   - *Signal at once.* Reconnect Reception as soon as the path changes, rather
     than after the old TCP connection times out. Setup messages wait only for
     that reconnect.
   - *Overlap paths.* Start the new ICE connection while the old one still
     works. The sender routes the stream to both (`route` already takes a list
     of connections), and the receiver drops duplicates by sequence (already
     counted). Retire the old connection when the new one is connected or the
     old one fails.
   - *Recover the gap.* Packets lost during the switch are requested again
     (NACK) within the Response time.
   - *Targets.* No audible gap when both networks overlap (Wi-Fi fading while
     mobile data is up). Under about 1 s when Wi-Fi drops abruptly (bounded by
     gathering plus one signalling round trip plus checks). Measure with the
     monitor and phone logs: walking out of Wi-Fi range, Wi-Fi off, airplane
     mode on/off.
   - Later option, only if the measurement needs it: a standby connection
     pre-gathered on the other interface.
2. **Hardware test environment (owner, 2026-11-27).** About 15 endpoints for
   €300–400, mostly second-hand: Android phones, tablets and TV boxes, iPhones,
   Raspberry Pis, mini PCs, USB audio interfaces, HiFiBerry boards, Class-D
   amplifiers, Bluetooth receivers, Chromecast Audio and new microcontroller
   boards. Real speakers make audio quality judgeable, and the mix of devices
   exercises calibration. What each needs from us:
   - *Already works:* iPhones, mini PCs running Windows.
   - *Linux shell (next platform, small):* Raspberry Pi with HiFiBerry or a USB
     interface, mini PCs running Linux, amplifiers behind them. One ALSA shell
     (PipeWire where present) plus a headless Device started by the CLI. No app
     UI is needed; the CLI and the Web UI already work. The Windows shell was
     about 360 lines.
   - *Android (larger):* phones, tablets and TV boxes. Needs an Oboe/AAudio
     shell and an Android host app (OTP runtime, the shared web frontend in a
     WebView, as on iOS). This is most of the endpoints, so it follows Linux.
   - *Outputs of a Device, not Devices:* Bluetooth receivers (the OS output of a
     phone or Pi; their large, variable latency is exactly what calibration
     must measure) and Chromecast Audio (the Cast receiver buffers and times
     playback itself, so Session timing cannot be enforced; a protocol
     experiment only).
   - *Microcontrollers (open question):* they cannot run BEAM, ICE or the
     Session's signed control. Either a nearby Device feeds them over the LAN
     with a minimal timed-PCM protocol, or AtomVM-class runtimes are evaluated
     later. Decide when the boards are chosen.
   - *Multichannel interfaces:* the engine is stereo end to end today. One
     Device driving several speakers needs multichannel output and channel
     routing, which also belongs to the DSP step.
3. **Automatic calibration.** Speaker and microphone calibration under the
   existing Calibration consent: measure each speaker's latency and level with
   a known signal, then correct the Playback Offset and gain per Device.
   Software scheduling is already within a fraction of a millisecond; physical
   speaker timing is not measured yet. This is the step that measures it.
4. **DSP and immersive audio.** An object/channel renderer over calibrated
   speaker positions, then reverb experiments. **Open question (owner,
   undecided):** which immersive format to target. Dolby Atmos, DTS:X and
   Auro-3D decoders need licences from their owners; IAMF (AOMedia, royalty-free,
   objects and channels) and ADM/BW64 are open. A renderer built on objects
   works with whichever decoder supplies them.
5. **Scale (research, unresolved).** Millions of Devices: how streams reach
   listeners (listeners relaying to listeners, a bounded fan-out tree), how
   Reception's random sample bounds introductions, and how DSP could be
   distributed across the Session's computing capacity. Measure fan-out
   before claiming support; do not raise limits instead.

## Decisions in force

- **Erlang decides, the engine executes, audio stays native.** No PCM or
  encoded audio through Erlang. One engine (C++: libjuice ICE, libsrtp, FLAC,
  libsamplerate, NACK) with a thin shell per platform; one transport,
  `engine_flac_srtp_v2`. See [AUDIO_ENGINE.md](AUDIO_ENGINE.md).
- **Drift is slewed; discontinuities re-position (2026-11-27).** Clock drift is
  slewed through the resampler (at most 1000 ppm). A hole of more than 5 ms in a
  device's timeline, or an error over 20 ms, re-positions at once.
- **Continuous media follows the shared Session schedule.** Sample positions
  and explicit Session-time mappings decide playback; arrival time does not.
  Each Device reads UTC itself; Session time is UTC.
- **Response time:** Automatic (default) asks for 2.5 times the gossiped,
  sample-weighted Session delay; 250 ms and 2 s are fixed signed choices.
- **No Manager; boards and gossip (2026-11-19).** Devices meet through
  Reception (a sticky random sample of at most 32 neighbours). Signed,
  grow-only request boards; signed publication notes. Every Session message is
  sealed end to end. A join certificate signed by the invitation key proves
  admission per request; there is no membership list.
- **Need-to-know Sessions.** No Device needs to know or reach everyone. ON AIR
  Devices push "subscribe to my audio" and "open your speakers"; listeners do
  not discover sources. Routine checks stay on relevant peers and active
  streams; Session-wide reads belong to an explicit Inspector.
- **One Device request/approval pipeline.** The executing Device authenticates
  the requester, checks rights and local consent, approves manually or
  automatically, then acts. Signatures and evidence are verified for each
  request; verification results are never cached.
- **Session, Device, privileges** (`grant`, `on_air`, `end_session`); no roles.
  Holding the invitation link is enough to participate; links last forever.
  Leave keeps privileges; End is separate and not a priority.
- **Device consent is the user's own:** Always / Ask / No per use. Calibration,
  Processing and Inspect are separate consents; Inspect gates private
  diagnostics and log reads.
- **Rights are signed grants held by the requester (decided 2026-11-19, not
  built).** An approval is signed and given to the requester; switching to No
  refuses future requests only; only a kick or ban ends a grant. Current code
  still uses a shared statement where No revokes. Kick is not Ban; Ban is not
  implemented.
- **Playback continues in the background and when locked, on every Device;
  joins never interrupt other Devices' playback.**
- **OTP ownership is mandatory.** A native stream stops when its owning OTP
  process stops; the engine is linked to its owner.
- **Every Device behaves the same** regardless of platform: one Device API,
  one settings file, one CLI (`beamaudio`, `.cmd` launcher on Windows).
- **One default way; cleanup in passes.** No alternative methods, fallbacks or
  compatibility paths. Breaking compatibility is accepted.
- **Shared frontend.** Web, macOS, iOS and Windows render the same assets; page
  zoom scales only the page area (2026-11-27).
- Reception stays a small opaque service; nothing here needs a Reception update.
- Crash notices stay visible in chat; engine crash reports are posted in full
  during development. Version on every home page: `0.<OpenSound commit count>`.

## Platform audio

| Platform | Playback | Microphone | System audio (ON AIR) |
|---|---|---|---|
| macOS | Core Audio | Core Audio | process tap, excludes all engines |
| iPhone | RemoteIO | RemoteIO | system broadcast (upload extension) |
| Windows | WASAPI | WASAPI | process loopback, excludes its own engine |
| Android, Linux | — | — | planned (Oboe/AAudio, PipeWire/ALSA) |

Track requests (Next/Previous) work only with Music on macOS.

## Known issues

- Handover after a network change is slow (see Next 1).
- Opening Chat disturbed playback even on Wi-Fi, and the HTML UI froze for
  several seconds (2026-11-20). Cause unknown, not reproduced since; confirm
  whether it still happens before investigating.
- Windows: output stays on the device that was default when playback started.
  A second Device's engine on the same PC is captured by ON AIR.
- Windows integration baseline (2026-11-20): 17 passed, 8 failed, 10 macOS-only.
  Stale integration assertions and multi-Device timeouts need reconciling.
  The normal EUnit runner is blocked by the broken
  `ba_audio_catalog_events_tests.erl`. Two unit tests assume macOS or call a
  removed function (PROGRESS 2026-11-27).
- Packaged Mac apps must link `ei` from the OTP runtime they ship (dev builds
  link Homebrew's, built for the host macOS).
- Stale Web Device records (`running.json` without a process) still need
  explicit inspection.

## Backlog

**Cleanup (remaining passes).** One request behaviour; erlfmt + elvis, one
module per concept; the `dsp` consent that gates nothing (revisit with
Processing); `audio_automation=false` observer states; test-only exports;
component docs describing removed behaviour; PROGRESS.md condensation.

**Rights.** Requester-held signed grants; unify pending request state; time-limited
grants; per-Session trust differences; boards as replicated logs so a returning
`grant` holder sees requests made while offline; Ban.

**Audio.** Mac ON AIR from chosen apps only (a process tap of selected
applications); follow default-device changes on every shell; a playback test
with a known tone started and stopped by the test (counters alone can pass for
silence); TURN only if real cross-network checks show it is needed.

**Topology.** Clock master on an ON AIR Device; direct control transport instead
of routing control through Reception; evaluate SWIM-style dissemination.

**Store distribution and invitation links (2027).** https invitation links on an
owned domain (Universal Links, App Links, Windows App URI Handlers) with a
landing page (`OpenSound/src/Apps/InvitePage`) and a `beamaudio://` fallback;
App Store (owner, in progress), Microsoft Store (MSIX), Google Play (no Android
app yet).

## OpenSound iOS — App Store release tasks

1. **Privacy manifest:** bundle `PrivacyInfo.xcprivacy`; declare data
   collection and required-reason APIs.
2. **Erlang/OTP:** bundle upstream copyright, licence and third-party notices.
3. **Engine libraries:** collect notices for libFLAC, libsrtp, libsamplerate,
   cpptrace, libjuice (MPL-2.0), nlohmann/json and OpenSSL's libcrypto.
4. **Attribution:** make complete third-party notices accessible in the app.
5. **Verification:** build a Release archive, inspect binaries/resources and
   generate Xcode's privacy report.

Reference: `OpenSound/docs/iOS/RELEASE_LICENSE_AUDIT.md`.
