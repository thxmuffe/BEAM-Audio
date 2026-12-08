#!/bin/bash
# Build the reusable core and prepare target runtimes; never build product apps.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
PLATFORM=$(uname -s)
case "$PLATFORM" in
  MINGW*|MSYS*|CYGWIN*)
    # Windows (Git Bash): pinned OTP/rebar3, the core and the audio engine.
    python "$ROOT/scripts/platforms/Windows/setup.py"
    OTP="$ROOT/builds/intermediates/Windows/otp"
    TOOLS="$ROOT/builds/intermediates/tools"
    export PATH="$OTP/bin:$TOOLS/elixir/bin:$PATH" REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache" MIX_HOME="$TOOLS/mix" HEX_HOME="$TOOLS/hex"
    (cd "$ROOT" && "$OTP/bin/escript.exe" "$ROOT/builds/intermediates/tools/rebar3" compile)
    MIX_REBAR3="$TOOLS/rebar3" bash "$ROOT/services/reception/build.sh"
    python "$ROOT/scripts/place-elixir-runtime.py"
    python "$ROOT/scripts/platforms/Windows/build-engine.py"
    chmod +x "$ROOT"/aliases/*
    echo "BEAM Audio build complete: windows. Artifacts: $ROOT/builds"
    exit 0 ;;
esac
TARGET=${1:-all}
case "$PLATFORM" in
  Linux)
    USAGE='Usage: ./build.sh [all|linux] (Erlang core and Device Web; no native audio)'
    case "$TARGET" in
      -h|--help) echo "$USAGE"; exit 0 ;;
      all|linux) ;;
      *) echo "$USAGE" >&2; exit 2 ;;
    esac
    ;;
  Darwin)
    case "$TARGET" in
      -h|--help) echo 'Usage: ./build.sh [all|mac|ios] (default: all; iOS device runtime)'; exit 0 ;;
      all|mac|ios) ;;
      *) echo 'Usage: ./build.sh [all|mac|ios]' >&2; exit 2 ;;
    esac
    if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
    export PATH="/opt/homebrew/bin:$PATH"
    ;;
  *) echo 'This script supports Linux, macOS and Windows (Git Bash).' >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then echo 'Only one target argument is supported.' >&2; exit 2; fi
if [ "$PLATFORM" = Linux ]; then
  for tool in erl elixir mix rebar3 python3; do
    if ! command -v "$tool" >/dev/null; then
      printf 'Missing %s. See %s for Linux setup.\n' "$tool" "$ROOT/README.md" >&2
      exit 1
    fi
  done
fi
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
(cd "$ROOT" && rebar3 compile)
if [ "$PLATFORM" = Darwin ]; then
  bash "$ROOT/services/reception/build.sh"
fi
python3 "$ROOT/scripts/place-elixir-runtime.py"
if [ "$PLATFORM" = Linux ]; then
  (cd "$ROOT/src/webapp" && rebar3 compile)
  echo "BEAM Audio build complete: linux. Artifacts: $ROOT/builds"
  exit 0
fi
if [ "$TARGET" = all ] || [ "$TARGET" = mac ]; then
  # Audio runs in the native engine under Erlang control.
  bash "$ROOT/scripts/platforms/macOS/build-engine.sh"
fi
if [ "$TARGET" = all ] || [ "$TARGET" = ios ]; then
  python3 "$ROOT/scripts/platforms/iOS/prepare-runtime.py" --target device
fi
chmod +x "$ROOT"/aliases/*
echo "BEAM Audio build complete: $TARGET. Artifacts: $ROOT/builds"
