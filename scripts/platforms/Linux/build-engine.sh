#!/bin/bash
# Build the audio engine executable for Linux (the no-sound-device adapter, for
# lab VMs) from the pinned libraries. Needs: g++, cmake, make, curl, and
# Erlang with erl_interface (libei) on the build machine.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
DEPS="$ROOT/builds/intermediates/engine-deps/Linux"
OUTPUT="$ROOT/builds/Audio/ba_audio_engine"
python3 "$ROOT/scripts/platforms/prepare-engine-deps.py" --platform Linux
EI=$(erl -noshell -eval 'io:format("~s",[code:lib_dir(erl_interface)]),halt().')
WORK="$ROOT/builds/intermediates/engine/Linux"
mkdir -p "$(dirname "$OUTPUT")" "$WORK"
FLAGS=(-std=c++17 -O2 -g -Wall -Wextra -I "$DEPS/include" -I "$EI/include")
OBJECTS=()
for SOURCE in "$ROOT"/src/Audio/native/audio_engine/*/*.cpp "$ROOT/src/Audio/native/audio_engine/adapters/Linux/adapter.cpp"; do
  OBJECT="$WORK/$(basename "$SOURCE").o"
  g++ "${FLAGS[@]}" -c "$SOURCE" -o "$OBJECT"
  OBJECTS+=("$OBJECT")
done
g++ "${OBJECTS[@]}" \
  -L "$DEPS/lib" -L "$DEPS/lib64" -L "$EI/lib" -lFLAC -lsrtp2 -lsamplerate -ljuice -lcpptrace -ldwarf -lzstd -lz -lei -lpthread \
  -o "$OUTPUT"
printf 'Built audio engine: %s\n' "$OUTPUT"
# The synth: its own program beside the engine (docs/PLAN.md, Synth and DSP processes).
g++ -std=c++17 -O2 -Wall -Wextra "$ROOT/src/Audio/native/synth/synth.cpp" -lpthread -o "$ROOT/builds/Audio/ba_synth"
printf 'Built synth: %s\n' "$ROOT/builds/Audio/ba_synth"
# The analysis: measurements on recordings, its own program too.
g++ -std=c++17 -O2 -Wall -Wextra "$ROOT/src/Audio/native/analysis/analysis.cpp" -o "$ROOT/builds/Audio/ba_analysis"
printf 'Built analysis: %s\n' "$ROOT/builds/Audio/ba_analysis"
