#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
cd "$ROOT"
rebar3 compile
python3 "$ROOT/scripts/place-elixir-runtime.py"
mkdir -p "$ROOT/builds/CLI" "$ROOT/builds/intermediates/CLI/ModuleCache"
if [ "$(uname -s)" = Darwin ]; then bash "$ROOT/Swarm_src/cli/build-keychain.sh"; fi
# Audio runs in the native engine (pinned libraries, built under builds/).
bash "$ROOT/scripts/platforms/macOS/build-engine.sh"
# The master settings every Device starts from (README: "Settings file").
bash "$ROOT/scripts/device-settings.sh" "$ROOT/builds/CLI/device.config"
printf '%s\nReady: %s/scripts/cli/beamaudio --help\n' "$("$ROOT/scripts/cli/beamaudio" --version)" "$ROOT"
