#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
# Erlang only: no native audio build or product checkout is needed.
cd "$ROOT"
rebar3 compile
cd "$ROOT/src/webapp"
rebar3 compile
# The master settings every Device starts from (src/cli/README.md, "Settings file").
mkdir -p "$ROOT/builds/webapp"
cp "$ROOT/src/base/configuration/device.config" "$ROOT/builds/webapp/device.config"
bash "$ROOT/src/webapp/build-ui.sh"
