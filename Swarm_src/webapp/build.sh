#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
# Erlang only: no native audio build or product checkout is needed.
cd "$ROOT"
rebar3 compile
cd "$ROOT/Swarm_src/webapp"
rebar3 compile
if [ "$(uname -s)" = Darwin ]; then bash "$ROOT/Swarm_src/cli/build-keychain.sh"; fi
# The master settings every Device starts from (Swarm_src/cli/README.md, "Settings file").
mkdir -p "$ROOT/builds/webapp"
bash "$ROOT/scripts/device-settings.sh" "$ROOT/builds/webapp/device.config"
bash "$ROOT/Swarm_src/webapp/build-ui.sh"
