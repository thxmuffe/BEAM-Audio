#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
cd "$ROOT"
rebar3 compile
mkdir -p "$ROOT/builds/CLI" "$ROOT/builds/intermediates/CLI/ModuleCache"
# Audio runs in the native engine (pinned libraries, built under builds/).
bash "$ROOT/scripts/platforms/macOS/build-engine.sh"
# The master settings every Device starts from (README: "Settings file").
cp "$ROOT/src/device/configuration/settings.config" "$ROOT/builds/CLI/settings.config"
printf 'Ready: %s/scripts/cli/beamaudio --help\n' "$ROOT"
