#!/bin/bash
# Build the reusable core and prepare target runtimes; never build product apps.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
PLATFORM=$(uname -s)
if [ "$#" -gt 1 ]; then echo 'Only one target argument is supported.' >&2; exit 2; fi
TARGET=${1:-all}
TARGET=${TARGET#--}  # `--core` is `core`
if [ "$TARGET" = ui ]; then exec bash "$ROOT/src/Apps/webapp/build-ui.sh"; fi
CORE=false; [ "$TARGET" != core ] || CORE=true
state="$ROOT/scripts/build-state.py"
cli_settings() {
  bash "$ROOT/src/Apps/webapp/build-ui.sh"
  mkdir -p "$ROOT/builds/Audio"
  bash "$ROOT/scripts/device-settings.sh" "$ROOT/builds/Apps/CLI/system.device.config"
}
# rebar3 can leave the compiled copy of a renamed or removed module behind, and
# packaging ships whatever it finds: our own applications are compiled afresh.
drop_compiled() { rm -rf "$ROOT"/builds/intermediates/control/default/lib/{ba_device,swarm}/ebin; }
case "$PLATFORM" in
  MINGW*|MSYS*|CYGWIN*)
    case "$TARGET" in
      -h|help) echo 'Usage: ./build.sh [all|windows|core|ui] (host runtime, CLI, Reception and audio engine; no apps)'; exit 0 ;;
      all|windows|core) ;;
      *) echo 'Usage: ./build.sh [all|windows|core|ui]' >&2; exit 2 ;;
    esac
    before=$(python "$state" begin)
    # Windows (Git Bash): pinned OTP/rebar3, the core and the audio engine.
    python "$ROOT/scripts/platforms/Windows/setup.py"
    OTP="$ROOT/builds/intermediates/Windows/otp"
    TOOLS="$ROOT/builds/intermediates/tools"
    export PATH="$ROOT/scripts/build-tools:$OTP/bin:$TOOLS/elixir/bin:$PATH" REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache" MIX_HOME="$TOOLS/mix" HEX_HOME="$TOOLS/hex"
    drop_compiled
    (cd "$ROOT" && "$OTP/bin/escript.exe" "$ROOT/builds/intermediates/tools/rebar3" compile)
    (cd "$ROOT/src/Apps/webapp" && "$OTP/bin/escript.exe" "$ROOT/builds/intermediates/tools/rebar3" compile)
    mkdir -p "$ROOT/builds/Apps/webapp"
    bash "$ROOT/scripts/device-settings.sh" "$ROOT/builds/Apps/webapp/system.device.config"
    bash "$ROOT/services/reception/build.sh"
    python "$ROOT/scripts/place-elixir-runtime.py"
    python "$ROOT/scripts/platforms/Windows/build-engine.py"
    cli_settings
    chmod +x "$ROOT"/aliases/*
    python "$state" finish "$before" windows
    echo "$(bash "$ROOT/scripts/cli/beamaudio" --version) build complete: windows. Artifacts: $ROOT/builds"
    exit 0 ;;
esac
case "$PLATFORM" in
  Linux)
    USAGE='Usage: ./build.sh [all|linux|android|core|ui] (host core, CLI and Device Web; core also builds local Reception; no native audio)'
    case "$TARGET" in
      -h|help) echo "$USAGE"; exit 0 ;;
      all|linux|android) ;;
      core) TARGET=linux ;;
      *) echo "$USAGE" >&2; exit 2 ;;
    esac
    ;;
  Darwin)
    case "$TARGET" in
      -h|help) echo 'Usage: ./build.sh [all|mac|ios|android|core|ui] (default: all; core builds host regression prerequisites, skipping iOS)'; exit 0 ;;
      core) TARGET=mac ;;
      all|mac|ios|android) ;;
      *) echo 'Usage: ./build.sh [all|mac|ios|android|core|ui]' >&2; exit 2 ;;
    esac
    if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
    export PATH="/opt/homebrew/bin:$PATH"
    ;;
  *) echo 'This script supports Linux, macOS and Windows (Git Bash).' >&2; exit 2 ;;
esac
if [ "$PLATFORM" = Linux ]; then
  for tool in erl elixir mix rebar3 python3; do
    if ! command -v "$tool" >/dev/null; then
      printf 'Missing %s. See %s for Linux setup.\n' "$tool" "$ROOT/README.md" >&2
      exit 1
    fi
  done
fi
before=$(python3 "$state" begin)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
export PATH="$ROOT/scripts/build-tools:$PATH"
drop_compiled
(cd "$ROOT" && rebar3 compile)
python3 "$ROOT/scripts/place-elixir-runtime.py"
if [ "$TARGET" = android ] || { [ "$TARGET" = all ] && [ -n "${ANDROID_HOME:-}" ] && command -v gradle >/dev/null; }; then
  bash "$ROOT/scripts/platforms/Android/build-android.sh"
  python3 "$state" finish "$before" android
  if [ "$TARGET" = android ]; then exit 0; fi
fi
cli_settings
if [ "$PLATFORM" = Darwin ] || [ "$CORE" = true ]; then
  bash "$ROOT/services/reception/build.sh"
fi
if [ "$TARGET" != ios ]; then (cd "$ROOT/src/Apps/webapp" && rebar3 compile); fi
if [ "$PLATFORM" = Linux ]; then
  python3 "$state" finish "$before" linux
  echo "$(bash "$ROOT/scripts/cli/beamaudio" --version) build complete: linux. Artifacts: $ROOT/builds"
  exit 0
fi
if [ "$TARGET" = all ] || [ "$TARGET" = mac ]; then
  # Audio runs in the native engine under Erlang control.
  bash "$ROOT/scripts/platforms/macOS/build-engine.sh"
  bash "$ROOT/scripts/platforms/macOS/build-keychain.sh"
fi
if [ "$TARGET" = all ] || [ "$TARGET" = ios ]; then
  python3 "$ROOT/scripts/platforms/iOS/prepare-runtime.py" --target device
fi
chmod +x "$ROOT"/aliases/*
if [ "$TARGET" = all ]; then
  python3 "$state" finish "$before" mac ios
else
  python3 "$state" finish "$before" "$TARGET"
fi
echo "$(bash "$ROOT/scripts/cli/beamaudio" --version) build complete: $TARGET. Artifacts: $ROOT/builds"
