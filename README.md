# BEAM Audio

<img src="src/Apps/styles/beam-audio.svg" width="96" height="96" alt="BEAM Audio logo">

BEAM Audio is an open-source **Erlang/OTP runtime for synchronized network audio and cooperative processing**. Independent Devices can publish and subscribe to live sound, voluntarily offer their speakers, microphones and computing resources, and gather in **Sessions**. Each Device derives Session time from UTC. A stream maps its audio sample positions to that timeline so receivers can schedule the same sound for the same time.

It is peer to peer: audio and messages are encrypted and go between the Devices in a Session. Reception only introduces them, and a TURN relay passes encrypted traffic on when two Devices cannot connect directly. Neither can open it.

The aim is to connect anything from a phone and a laptop to dedicated speaker endpoints, multizone sound systems, home cinemas and installations. Distributed DSP, spatial audio and automatic acoustic calibration are longer-term goals; they are not finished features.

## Platforms and compatibility

The Erlang core is portable, but **native audio support and application integration vary by platform**:

- **macOS:** BEAM runtime, Device CLI, and native Core Audio playback, microphone and system audio capture. The AVOIN Mac app bundles the engine.
- **Windows:** BEAM runtime and local web control. The AVOIN Windows build packages a WASAPI audio engine for capture and playback. See [validation and limits](docs/PROGRESS.md).
- **iOS:** AVOIN embeds BEAM and the audio engine. The native adapter provides playback and microphone capture. A user-started ReplayKit broadcast can share app audio. [Some sources deliver silence](docs/AUDIO_ENGINE.md). iPadOS has no separate validation.
- **Linux — core and services:** Erlang/OTP runtime and the Erlang Reception can run on Linux. A maintained Linux capture/playback adapter and complete Device packaging are not yet provided.
- **Raspberry Pi / ARM Linux — intended target:** Suitable for standalone speakers and processors once Linux audio adapters and deployment packaging are available.
- **Android — experimental:** The runtime and audio adapter work on emulators; not yet tried on a phone.
- **Web browsers — control interface:** The optional Device Web service exposes a local Device through a browser-based frontend. The browser is not itself a BEAM Audio playback engine.
- **Other OTP-capable systems — potential:** BSD and other compatible hosts may run parts of the Erlang stack, but have no project-specific audio integration.
- **Bare metal — experimental possibility:** Standard Erlang/OTP expects operating-system services. Running the system without a conventional OS would require a suitable BEAM/OTP port, networking and audio drivers; this is not supported today.

## How it works

**Erlang/OTP** manages Device lifecycles, permissions, subscriptions, Jobs and the shared playback timeline. **Reception** introduces Devices and routes opaque Session messages. The native C++ engine encodes FLAC and sends it over SRTP, with libjuice handling ICE connectivity. The engine and platform adapters handle capture, recovery, buffering and playback. Audio payloads stay in native code. Devices retain control over their own resources.

The system is designed for IP networks, from local networks to the internet. Reception and WebRTC help with discovery and connectivity, but firewalls, NAT policies and network conditions can still prevent a connection.

## Contributing

Contributions of tooling, bug fixes and optimizations are welcome. For a specific
new feature, consider contributing it here or building your own BEAM Audio
application: [how to extend BEAM Audio](docs/EXTENDING.md).

Every contributor, human or agent, reads the [design principles](docs/DESIGN.md#2-principles)
before changing anything, and follows [AGENTS.md](AGENTS.md).

## Project status and getting started

Automated checks cover Session control and parts of native media scheduling and recovery. Physical speaker alignment, uninterrupted playback and full cross-platform interoperability still need validation. See [current validation](docs/PROGRESS.md).

### Get the CLI and WebApp

There is no ready-made download yet. Install the tools listed under
[requirements](#requirements), then:

```sh
git clone https://github.com/thxmuffe/BEAM-Audio.git
cd BEAM-Audio
./build.sh core
export PATH="$PWD/scripts/cli:$PATH"
beamaudio ui
```

The last command starts a Device and opens its WebApp in the browser. Stop it with
`beamaudio stop all --yes`. More: [CLI](src/Apps/cli/README.md), [WebApp](src/Apps/webapp/README.md).

### Working on the code

When opening the parent folder containing both repositories in VS Code, its
`.vscode/settings.json` adds `BEAM-Audio/aliases` and `AVOIN/aliases` to the integrated terminal's
PATH. Open a new terminal after changing these settings. Commands such as
`build`, `beamaudio`, `deploy`, `testall`, `regress-test` and `measure-test` then work from any current
directory in that terminal. Windows uses Git Bash for these shell wrappers.

With the workspace aliases on PATH, plain `build` and `testall` follow
the working directory. In the parent they run BEAM Audio first, then
AVOIN. Inside either checkout (including subdirectories) they select
only that repository. Run the parent build first on a fresh checkout and
after core changes. Product builds reuse the prepared core artifacts.
`build ui` targets only WebApp assets and `build core` explicitly requests
host prerequisites. `regress-test` runs the slow tests and `measure-test` the
measurements; `testall` leaves both out. Add `list` to preview a selection.
Tests are grouped by their source repository, including integration tests
that still need artifacts from both builds.

For host-only development and regression prerequisites, run `build core`
(workspace alias) or `./build.sh core` from this checkout. This builds the
Erlang runtime/CLI, local Reception and host audio engine on macOS/Windows;
Linux builds the core, Reception and Device Web without native audio. It skips
product apps/UI packaging and iOS runtime preparation. Existing build tools
reuse their caches; the native engine build still recompiles its sources.
Run `regress-test 16 5` afterwards; regression tests use the existing outputs
and do not build them. Rebuild before testing source changes.

On Linux, `./build.sh` builds the Erlang core and Device Web service. It does
not build a native app or audio engine.

### Requirements

On macOS, install Xcode and `brew install erlang elixir rebar3 cmake pkgconf`.
On macOS and Linux, install Erlang/OTP **29.1.2**, Elixir **1.20** built for
OTP 29, rebar3 and Python 3, and set up Hex with `mix local.hex --force` on a
fresh machine. On Windows, install only Git Bash, Python 3 and Visual Studio's
C++ tools: `./build.sh` fetches pinned OTP, Elixir, Hex and rebar3 into
`builds/intermediates/` itself, so no system Elixir or `mix local.hex` is needed.
From the `BEAM-Audio` checkout:

```sh
./build.sh
```

The first build fetches the project dependencies. Compiled code and staged
runtime files go under `builds/intermediates/`.

For the shared test runner, check out `AVOIN/` next to `BEAM-Audio/` and
install Node.js 22 or newer for the web tests. For the browser test, set
`BA_TEST_CHROME` to the full path to a Chromium or Chrome executable.
From `BEAM-Audio/`, prepare Reception before the first run. The Session smoke
tests start this build on loopback.

```sh
bash services/reception/build.sh
bash ../AVOIN/scripts/test-all.sh --list
bash ../AVOIN/scripts/test-all.sh
```

Use `--match TEXT` for a subset. A Linux run cannot validate native Apple
or Windows apps or audio. See the [test guide](tests/Swarm/README.md) for coverage,
platform prerequisites and exit codes.

See [building and platform setup](docs/BUILDING.md), [headless Device CLI](src/Apps/cli/README.md), [local Device Web service](src/Apps/webapp/README.md), and [audio architecture](src/Audio/native/audio_engine/README.md). For the current design and progress, see [terminology](docs/DESIGN.md), [development plan](docs/PLAN.md) and [validation record](docs/PROGRESS.md).

The separately developed **AVOIN App** is the commercial user interface built on this open-source core. BEAM Audio can be built and used without it.

Licensed under [Apache 2.0](LICENSE); third-party components retain their own notices.
