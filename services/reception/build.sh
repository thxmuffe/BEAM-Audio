#!/bin/bash
# Compile the local Reception into builds/Swarm/Reception.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
export REBAR_CACHE_DIR="$ROOT/builds/intermediates/rebar-cache"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    # Windows (Git Bash): the pinned OTP and rebar3; nothing is installed system-wide.
    OTP=${BA_OTP_ROOT:-$ROOT/builds/intermediates/Windows/otp}
    TOOLS="$ROOT/builds/intermediates/tools"
    [ -f "$TOOLS/rebar3" ] && [ -f "$OTP/bin/escript.exe" ] || python "$ROOT/scripts/platforms/Windows/setup.py"
    PATH="$OTP/bin:$PATH" "$OTP/bin/escript.exe" "$TOOLS/rebar3" compile ;;
  *) rebar3 compile ;;
esac
