#!/bin/bash
# Build the in-process audio engine for the iPhone app as one static library:
# engine, iOS adapter, pinned libraries and the iOS OTP runtime's own ei.
# Also builds the same whole engine with an extension-safe iOS adapter.
# Usage: build-engine.sh device|sim   (the OTP runtime must be prepared first)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TARGET=${1:-device}
case "$TARGET" in
  device) PLATFORM=iOS SDK=iphoneos MIN=-miphoneos-version-min=17.0 ;;
  sim) PLATFORM=iOS-sim SDK=iphonesimulator MIN=-mios-simulator-version-min=17.0 ;;
  *) echo 'Usage: build-engine.sh device|sim' >&2; exit 2 ;;
esac
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
python3 "$ROOT/scripts/platforms/prepare-engine-deps.py" --platform "$PLATFORM"
DEPS="$ROOT/builds/intermediates/engine-deps/$PLATFORM"
EI="$ROOT/builds/intermediates/iOS/otp-$TARGET/lib/erl_interface-5.8.2"
WORK="$ROOT/builds/intermediates/iOS/engine-$TARGET"
SYSROOT=$(xcrun --sdk "$SDK" --show-sdk-path)
rm -rf "$WORK"; mkdir -p "$WORK/objects"
FLAGS=(-std=c++17 -O2 -g -Wall -Wextra -arch arm64 -isysroot "$SYSROOT" "$MIN" -I "$DEPS/include" -I "$EI/include")
archive() {
  local name=$1; shift
  if ! xcrun --sdk "$SDK" libtool -static -o "$WORK/$name" "$@" 2>"$WORK/$name.log"; then
    cat "$WORK/$name.log" >&2
    return 1
  fi
  sed '/has no symbols/d' "$WORK/$name.log" >&2
}
OBJECTS=()
for SOURCE in "$ROOT"/Audio_src/native/audio_engine/*/*.cpp "$ROOT/Audio_src/native/audio_engine/adapters/iOS/adapter.mm"; do
  OBJECT="$WORK/objects/$(basename "$SOURCE").o"
  xcrun --sdk "$SDK" clang++ "${FLAGS[@]}" -fobjc-arc -c "$SOURCE" -o "$OBJECT"
  OBJECTS+=("$OBJECT")
done
archive libba_audio_engine.a "${OBJECTS[@]}" \
  "$DEPS/lib/libFLAC.a" "$DEPS/lib/libsrtp2.a" "$DEPS/lib/libsamplerate.a" "$DEPS/lib/libjuice.a" "$DEPS/lib/libcpptrace.a" "$EI/lib/libei.a"
printf 'Built iOS audio engine: %s\n' "$WORK/libba_audio_engine.a"

# Reuse identical core/dependency objects; only the platform host is different.
xcrun --sdk "$SDK" clang++ "${FLAGS[@]}" -fobjc-arc -fapplication-extension \
  -DBA_BROADCAST_ENGINE_HOST=1 -c "$ROOT/Audio_src/native/audio_engine/adapters/iOS/adapter.mm" \
  -o "$WORK/objects/extension_adapter.o"
CORE_OBJECTS=()
for OBJECT in "${OBJECTS[@]}"; do
  if [[ "$OBJECT" != */adapter.mm.o ]]; then CORE_OBJECTS+=("$OBJECT"); fi
done
archive libba_audio_engine_broadcast.a \
  "${CORE_OBJECTS[@]}" "$WORK/objects/extension_adapter.o" \
  "$DEPS/lib/libFLAC.a" "$DEPS/lib/libsrtp2.a" "$DEPS/lib/libsamplerate.a" "$DEPS/lib/libjuice.a" "$DEPS/lib/libcpptrace.a" "$EI/lib/libei.a"
printf 'Built broadcast audio engine: %s\n' "$WORK/libba_audio_engine_broadcast.a"
