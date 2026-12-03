#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
case "$(uname -s)" in
  # Windows (Git Bash): pinned OTP, Web Device identity slots and the native AAC host.
  MINGW*|MSYS*|CYGWIN*) exec python "$ROOT/src/webapp/run-windows.py" "$@" ;;
esac
bash "$ROOT/src/webapp/build.sh"
# The master settings the build copied (src/device/configuration/settings.config).
export BA_DEFAULT_SETTINGS="$ROOT/builds/webapp/settings.config"
exec erl -noshell \
  -pa "$ROOT"/builds/intermediates/control/default/lib/*/ebin \
      "$ROOT"/builds/webapp/default/lib/*/ebin \
  -s ba_device_web_cli main -extra "$@"
