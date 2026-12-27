# Building after the repository split

Successful platform builds record the Git commit and source fingerprint
under `builds/intermediates/build-state/`. AVOIN checks local builds before
packaging. Run `build` at the workspace root after updating core or when
the record is missing. UI-only builds and explicitly supplied SDKs skip
the local checkout check.

Core uses `ba_*` / `ba_device` / `BA_*`. AVOIN resolves the sibling core through
`BEAM_AUDIO_ROOT`. Product sources are not needed for core compilation. Generated
artifacts live under each repository's `builds/` directory.

## Where things live

The repository is split at the top. `Audio_src/` holds what is specific to
audio, streams included because they use RTP. `Swarm_src/` holds everything
else and is the default when in doubt; code moves from it to `Audio_src/`.
`Audio_tests/` and `Swarm_tests/` follow the same split.

Inside both, the Erlang source is one folder per part, listed lowest first. A
module calls only its own part and the parts below it. The dependency check
(`Swarm_tests/control/dependency-check.escript`) reads each module's place from its
folder and fails on any upward call; none are left. It also fails on a new call
from Swarm to Audio. The known ones are in `swarm-audio-baseline.txt` beside
it, which may only shrink. Where a lower part must
reach a higher one, the application environment names the module
(`network_events`, `gossip_lanes`, `session_reports`, `private_reads`, `stream_payload`) or the
higher part subscribes to an event ([plan](PLAN.md), "Code structure").

| Location | Part | Responsibility |
| --- | --- | --- |
| `Swarm_src/base/` | base | Settings and configuration (`configuration/`, with the master `device.config`), encoding and signing helpers (`protocol/`), Session scope, published state, incident records (`ba_trace`) |
| `Swarm_src/time/` | time | SNTP, UTC mapping and scoped clock supervision |
| `Swarm_src/network/` | network | Local IP, network changes, direct ICE paths and Reception transport |
| `Swarm_src/session/` | session | Joining, neighbour selection, chat, gossip, requests and privileges. `swarm_network_events` handles transport events and exclusion checks. `ba_session_operations` owns name resolution, validation and rename. |
| `Audio_src/streams/` | streams | Subscriptions and publications, stream setup (host, builder, routing) and failover, the connection map, Response time; reaches what it carries only through `ba_stream_payload` |
| `Audio_src/{engine,io,calibration,synth,diagnostics}/` | audio | The engine host (`engine/`), capture and playback and the streams' payload (`io/`, `ba_audio_payload`), calibration and analysis, the synth, audio diagnostics |
| `Swarm_src/device/`, `Audio_src/device/` | device | Wires the parts together on one Device: state, label, facts, monitoring; its audio Worker in `Audio_src/device/` |
| `Swarm_src/assistant/` | assistant | The AI client and its providers; the MCP adapter for desktop AI clients (`mcp/`) |
| `Swarm_src/bridge/`, `Swarm_src/cli/`, `Swarm_src/` root | edge | Shared Device API and what the /ai assistant may run of it (`ba_assistant_tools`), pushed views, host bridges (native host pieces in `platforms/`); network CLI commands, root supervisor and runtime entry point |
| `Audio_src/` root, `Audio_src/cli/`, `Audio_src/bridge/` | edge | OTP application description and callback, combined CLI and Device API providers for BEAM Audio controls, monitoring, readiness and owner-only maintenance |
| `Swarm_src/webapp/` | edge | Independently built local HTTP bridge, not the product frontend |
| `Swarm_src/styles/` | Artwork and styles shared by the websites and WebApps |
| `Audio_src/native/audio_engine/` | C++ media engine; OS bindings in `adapters/`, shared code grouped by responsibility |
| `services/reception/` | Independently deployed introduction/opaque routing service |
| `Audio_tests/`, `Swarm_tests/` | Core unit tests in `unit/`; cross-component/integration checks beside it. Shared CLI test tools are in `Swarm_tests/control/` |
| `scripts/`, `builds/` | Repository tooling; ignored generated artifacts |
| Sibling AVOIN `src/Apps/` | Product apps, shared frontend, branding and packaging |

The root `rebar.config` explicitly selects Erlang source directories; DeviceWeb,
the native engine and Reception have their own builds. Core builders must not
require the product checkout. Product builders resolve BEAM_AUDIO_ROOT.

Each local invitation/gossip scope has a ba_session_sup tree under ba_session_trees_sup. Its parent
ba_sessions_sup also owns the coordinator; they restart together. Device-wide
identity/configuration and Reception connections remain outside that group. Read [design](DESIGN.md)
and the [ownership report](OTP_OWNERSHIP.md) before changing failure boundaries.
Runtime modules keep their stable names; folders do not define Erlang namespaces.
Completed moves and speculative layouts are in [old stuff](old-stuff/2026-12-07/README.md).

## Website

Run `bash Swarm_src/Website/build.sh` for the static site in `builds/Website/`.
See the [website guide](../Swarm_src/Website/README.md) for requirements and publication.

## Root build commands

The root entry points are `AVOIN/build.sh` and `BEAM-Audio/build.sh` for
Linux, macOS and Windows (Git Bash). The workspace command `build` selects the current repository or both at the workspace root.
There are no PowerShell scripts or `.cmd` build wrappers.
They work from any current directory; run the script belonging to the repository
you want to build. Workspace builds run BEAM-Audio first. Core builders never require product sources.

For frontend edits, run `build ui` in the workspace or `./build.sh ui` from
AVOIN. This refreshes `AVOIN/builds/WebApp/` using the shared core
artwork and skips compilation. Reload a browser serving those assets.
Bundled apps need a separate rebuild. Use the word on its own.

From AVOIN on macOS:

```sh
./build.sh          # products for both Mac and physical iPhone
./build.sh mac      # Mac only
./build.sh ios      # physical iPhone only
./build.sh help
```

From AVOIN on Windows (Git Bash, e.g. the VS Code terminal):

```sh
./build.sh
```

In BEAM-Audio these prepare/compile the core runtime and the native audio
engine for the chosen targets (on Windows: pinned OTP and rebar3, the core and
`ba_audio_engine.exe`); they do not build commercial UIs,
CLI or independently deployed services. In AVOIN they then build the
products: `builds/macOS/AVOIN.app`, `builds/iOS/Debug-iphoneos/AVOIN.app` or
`builds/Windows/AVOIN/AVOIN.exe`. Existing component builders may recheck core
inputs; native tools reuse their normal build caches. These are incremental
builds from the current local checkouts, not Git pulls, clean builds or release
publication. First runs may download large pinned dependencies. Mac requires
installed OTP/rebar3 and Xcode tooling; Windows requires Python and Visual Studio
C++ tools plus the existing app build prerequisites. Bootstrap scripts use private
core caches rather than installing dependencies globally.

Xcode's GUI does **not** need to be open for terminal builds. iPhone terminal
builds are unsigned verification builds; normal device installation/signing
remains through your existing Xcode workflow. The root scripts neither launch
apps nor deploy devices/services. `BEAM_AUDIO_ROOT` overrides the sibling core
location for product scripts. Windows root commands currently use the pinned
private OTP/native runtime prepared in BEAM-Audio/builds.

Validation of these wrappers: Bash syntax/help and fail-fast orchestration
review on Mac. Windows product builds run through `build` (Git Bash), which
delegates to Python.


Use sibling `BEAM-Audio/` and `AVOIN/` checkouts. `BEAM_AUDIO_ROOT` selects a
different core checkout for app shell/Python builders; pass the same setting
to Xcode when using a different layout. `AVOIN_ROOT` locates product sources
for core-owned UI/integration checks. Existing keychain/DPAPI identifiers, bundle
IDs, protocol names and Erlang module names are preserved.

## Fixed local IP at runtime

Set `BA_LOCAL_IP` in the Device process environment before it starts to bind
both peer and native audio ICE to one IP already assigned to that machine or
network namespace. Use a numeric address, not a hostname, wildcard or port.
Each socket still obtains a local port, and ICE still checks connectivity.
Without the variable, both paths discover interfaces as before. With it, neither
ICE path enumerates interfaces; restart the Device with a new value to change
the bind address. It does not configure the OS, change Reception, STUN or TURN
settings, or make a private address reachable from another network.

On one host, after building the core and local Reception, use the existing
regression with the fixed address:

```sh
BA_LOCAL_IP=127.0.0.1 python3 Swarm_tests/control/session-load.py --devices 16
```

For a multi-host installation, give each host its own assigned IP, never
`127.0.0.1`. The current load script itself runs on one host. Its
`--loopback-ice` shortcut uses the same fixed address and disables external
STUN for that run.

## Linux

Install the tools listed in the [README](../README.md#requirements).
Run `build` at the workspace root or `./build.sh` in each repository, core first. BEAM-Audio compiles the Erlang core and
Device Web and stages the Elixir runtime. AVOIN assembles its web UI in `AVOIN/builds/WebApp/`. Neither build starts
services or produces a native Linux audio app.

From AVOIN, run `../BEAM-Audio/scripts/cli/beamaudio web --assets builds/WebApp`
to serve the UI from a local Device; it prints the URL (`--no-open` skips the browser).
No audio hardware is used unless you enable it.

## BEAM Audio

From BEAM-Audio:

```sh
./build.sh          # macOS, or Windows from Git Bash
```

On a Mac: OTP 29.1.2 / ERTS 17.1.1, rebar3, Elixir 1.20 (`brew install elixir`)
and Xcode command-line tools. On Windows the build fetches the pinned OTP/rebar3
and Elixir 1.20.5 (precompiled for OTP 29) itself. Pinned downloads go
to the ignored `builds/`. Core compile does not need AVOIN. Use the CLI
(`scripts/cli/beamaudio`) to inspect Devices.

On macOS and Windows, `AVOIN/build.sh` and `BEAM-Audio/build.sh` also compile the local
Reception and its dependencies into `BEAM-Audio/builds/Reception/default`.
`scripts/regress-test 16 5` uses the existing builds and starts a separate local
Reception with the test's settings; it does not fetch dependencies or compile.
Production Reception is built separately by its Docker build.

Open the parent folder containing both checkouts in VS Code. Its
`.vscode/settings.json` adds `${workspaceFolder}/BEAM-Audio/aliases` to new
integrated terminals on Windows and macOS. Then `build`, `beamaudio`,
`regress-test 16 5`, `deploy`, `testall` work from any directory within those terminals.
`build` forwards its arguments to the selected build scripts (for example,
`build help` or `build web`). After changing
the settings, close old terminals and create a new terminal. Builds do not
modify shell profiles or the user's or system's PATH. `deploy azure` runs the sibling
AVOIN checkout's `scripts/azure-lab.py`; set `AVOIN_ROOT` to use a different checkout.
`deploy ios` instead builds the iPhone app as Xcode's Run does, installs it on
every connected iPhone with Developer Mode on, and launches it without a
debugger (`deploy ios "iPhone XR"` for named iPhones only).

`testall list` lists the test catalog; `testall` runs automatic tests and
`testall all` includes regressions. `--verbose` also prints CPU and memory each
second; a failed test's log always has them. Device operations
such as `beamaudio ui`, `beamaudio monitor` and `beamaudio inspect` already use
the `beamaudio` command and need no separate aliases.

`scripts/build-tools/mix` (and `mix.bat` on Windows) keeps `build.sh` from
downloading the Elixir libraries' own test and documentation tools.

Elixir is needed for one library: ex_ice, the ICE agent of the OTP layer's
direct paths, pure BEAM code, Apache-2.0. rebar3 builds it through
the rebar_mix plugin; `scripts/place-elixir-runtime.py` (run by `build.sh`)
puts Elixir's own `elixir` and `logger` applications beside the core's, where
launchers and packagers find them, and relx includes them in the Mac release.
The same script corrects ex_turn 0.2.3, which drops channel data that a TURN server
pads to four bytes. It stops the build if a new version no longer has that line.
The earlier Elixir/Rust transport (ex_webrtc with DTLS/SCTP for OTP
distribution) stays removed: records are signed and sealed and the river is
best-effort, so no DTLS, SCTP or native code is needed.

## Mac and iPhone

From AVOIN after native preparation above:

```sh
bash src/Apps/macOS/build-macos.sh
bash src/Apps/iOS/build-ios.sh device native
```

Mac output: `AVOIN/builds/macOS/AVOIN.app`. iPhone unsigned verification
output: `AVOIN/builds/iOS/Debug-iphoneos/AVOIN.app`. Sign/install/run with
`AVOIN/src/Apps/AVOIN.xcworkspace` in Xcode; select **AVOIN Both** to build the
Mac companion too. Runtime preparation may take time after an empty cache.
Unsigned compilation does not install the app or prove playback.

## Windows

The build fetches the pinned OTP/rebar3 itself (BEAM-Audio
`scripts/platforms/Windows/setup.py`). From the AVOIN checkout, run `./build.sh` in Git Bash. Open the output at
`builds/Windows/AVOIN/AVOIN.exe`.

`src/Apps/Windows/build-windows.py` is the single Python backend. Optional terminal usage:
`python src/Apps/Windows/build-windows.py --test` or Git Bash `./build.sh windows --test`. The build and a fresh MSVC launcher/
identity-helper compilation were validated on Windows.

Windows packages the shared frontend and BEAM Device runtime through DeviceWeb in
an installed Chrome/Edge window. Python, Windows OTP/rebar3 and Visual Studio
C++ tools are required. The audio engine is built by
`python scripts/platforms/Windows/build-engine.py` (AVOIN's build runs it):
it builds the pinned engine libraries with Visual Studio's CMake and Ninja under
`builds/intermediates/engine-deps/Windows`, links them statically (`/MT`) with
the WASAPI shell and writes `builds/CLI/ba_audio_engine.exe` and its `.pdb`.
`escript Audio_tests/macOS/audio-engine-sync.escript` runs on Windows too. See the
[Windows guide](../../AVOIN/docs/Windows/README.md).

## Ownership and checks

BEAM Audio contains project documentation, Reception and its Render/Docker
configuration, tools and checks. Product code and app packaging remain in
AVOIN/src/Apps. App platform guides are under `../AVOIN/docs/`; their
older command examples describe the monorepo unless updated here.
Shared runtime checks use the existing rebar3/component commands. No new tests
are introduced by the split. No service deployment is needed for local repairs.

## Release analysis

`scripts/check-runtime-calls.escript RUNTIME_ROOT` validates core BEAM imports
against the exports under `lib` without loading target NIFs. Mac product
packaging and iOS runtime preparation fail on missing calls. This validates static
exports, not native ABI compatibility or connection success. Desktop relx
includes SASL for OTP release-handler support; there are no hot upgrades.

## Test levels

There are two levels of tests, both registered in `scripts/run-tests.py`:

- **Automatic:** unit tests (EUnit, ExUnit, Swift, Node), smoke and
  integration checks. `python3 scripts/run-tests.py` runs them.
  The final summary counts the unit tests per suite.
- **Regression:** Session load at 16, 100 and 1000 Devices
  (`Swarm_tests/control/session-load.py`). `python3 scripts/run-tests.py --all`
  runs both levels.
  Use `python3 scripts/run-tests.py --regression-size 16` for the automatic
  tests plus only the 16-Device regression. The parent AVOIN workspace's
  VS Code task **Run Tests 16** runs that selection.

When the owner says "run all tests", run `--all`, regression included. In
ordinary development, choose the tests the change needs. A load size this
host cannot hold reports UNAVAILABLE, which never counts as passed.

## Portable builds

The core-builds workflow on main produces a common OTP 29 archive with
compiled modules, CLI, web service and static UI. Combine it with one
adapter from the same commit in a fresh directory. The desktop packages
use host OTP 29 on Linux and macOS. Windows includes its pinned runtime.
The common settings contain no saved Session. The Linux release additionally
bundles ERTS and a headless engine for Ubuntu 24.04 x86-64.
Its [headless defaults](../scripts/platforms/Linux/device.config) override
automation, consent and mic_live from BA_DEFAULT_SETTINGS. Auto-accept is off
so microphone and both calibration requests are refused. Saved Device
settings still win. Updating an existing VM preserves its choices.

On macOS and Linux, `build android` prepares both mobile runtimes and native
dependencies. Plain `build` includes them when ANDROID_HOME and Gradle are
available. See [Android tools](../Swarm_tests/Android/README.md). Actions also builds
the two-ABI runtime host APK as a separate test artifact.

Targets are linux and windows (x86-64), mac, ios and android (ARM64).
Mobile packages include target OTP libraries. iOS includes native engine
archives. Android is an embedding kit: the packages hold the runtime, and an app
builds the audio engine itself (`prepare-engine-deps.py --platform Android-arm64`,
then the bridge's CMake file with `-DBA_AUDIO_ENGINE=ON`; the NDK is found through
`ANDROID_HOME`). `prepare-runtime.py --target x86_64` prepares the emulator's runtime; the
[runtime host](../Swarm_tests/Android/README.md) starts either one in a test app.
Every push to main builds Linux independently. The publish-linux job updates
the lab-device prerelease with the current main runtime, its SHA-256 and
commit.txt. The tarball includes the Main and Share WebApp in assets/.
A manual main run with publish enabled also publishes versioned SDKs. Each
platform publishes its own as soon as it is built (platform-build.yml), so a
release can lack a platform whose build failed or is still waiting. mac and ios
build only in a manual run with apple enabled, because GitHub often has no macOS
runner free and then cancels the job after about 15 minutes. Pushes do not check
them: build them on a Mac with `./build.sh`. If such a manual run lost them, run
only the failed jobs again later with `gh run rerun RUN_ID --failed`; the release
gets the missing files.
These jobs do not update running services.
