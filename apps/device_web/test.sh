#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
bash "$ROOT/apps/device_web/build.sh"
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
export ERL_LIBS="$ROOT/builds/intermediates/control/default/lib"
cd "$ROOT/apps/device_web"
rebar3 eunit
