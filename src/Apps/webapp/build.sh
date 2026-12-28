#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
# Erlang only: no native audio build or product checkout is needed.
cd "$ROOT"
rebar3 compile
cd "$ROOT/src/Apps/webapp"
rebar3 compile
# The master settings every Device starts from (src/Apps/cli/README.md, "Settings file").
mkdir -p "$ROOT/builds/Apps/webapp"
bash "$ROOT/scripts/device-settings.sh" "$ROOT/builds/Apps/webapp/system.device.config"
bash "$ROOT/src/Apps/webapp/build-ui.sh"
