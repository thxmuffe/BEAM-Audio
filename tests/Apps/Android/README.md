# Android runtime host

A minimal app that starts the Erlang Device inside an Android app process, asks
it for one `snapshot` over the bridge and shows the reply. It tests the
runtime; it is not the product app. It has no web interface and no audio.

## Build and run

Needs the [Erlang and Elixir versions](../../../docs/BUILDING.md) of the core, Java 21,
Gradle 9.9.4 and an Android SDK (`ANDROID_HOME`) with `platforms;android-36`,
`build-tools;36.0.0`, `cmake;3.31.6` and `ndk;28.2.13676358`. From the repository root:

```sh
python3 scripts/platforms/Android/prepare-runtime.py
python3 scripts/platforms/Android/prepare-runtime.py --target x86_64
gradle -p tests/Apps/Android assembleDebug
adb install -r builds/intermediates/Android/host/build/outputs/apk/debug/beam-runtime-host-debug.apk
adb shell am start -n org.beamaudio.runtimehost/.MainActivity
adb logcat -s BeamHost BEAM
```

Prepare both targets again after changing Erlang code: the app packages the
prepared modules. Expect `Erlang connected after … ms`, then `SNAPSHOT {…}` with
`"request_id":"host-1"`. `BEAM` lines are Erlang's own output. The Device's log is
`adb shell run-as org.beamaudio.runtimehost cat files/state/runtime.log`.

Each start is a new Device: its identity seed is random, stays in the process
and is never logged or saved.

## How it fits together

- `src/Apps/bridge/platforms/Android/BeamRuntime.kt` unpacks the modules, sets the
  environment, listens on a socket file in the app's private folder (every app on a
  phone can reach 127.0.0.1) and starts Erlang. The first start of each
  installed version unpacks and is slower.
- `ba_beam_android.c` sends Erlang's output to logcat and calls `ba_beam_start`
  in the iPhone's `ba_beam.c`, which both platforms compile.
- Erlang starts one helper program, `erl_child_setup`. Android runs programs only
  from the native library directory, so it is packaged as
  `liberl_child_setup.so` with `useLegacyPackaging`.
- `ERL_INETRC` selects file lookup. On Linux, Erlang otherwise resolves its own
  host name during boot with `inet_gethost`, and stops when that is missing.

- `AudioEngine.kt` starts the [native audio engine](../../../docs/AUDIO_ENGINE.md) for apps
  that build it (`-DBA_AUDIO_ENGINE=ON`, after
  `prepare-engine-deps.py --platform Android-arm64`, `Android-arm32` and `Android-x86_64`). This host does not.

## Checked on 2026-12-24

The x86_64 build answered the snapshot on emulators with Android 10 (4 KB pages)
and Android 16 (16 KB pages). The arm64 build compiles and links, and all four
packaged native files have 16 KB alignment, but **it has not run on a device**.
Also untested: joining a Session, Reception and direct network paths, name
resolution, running in the background, and a release or Play build.

## Checked on 2026-12-31: Android 9

The minimum is now API 28. The arm64 build answered the snapshot on a headless
Android 9 emulator on an Apple Silicon Mac, Erlang connected after 737 ms. The
first packaging run ran out of Java memory on a Mac that was short of it; an
unchanged rerun succeeded. No audio engine, Session or real Android 9 device was tried.
