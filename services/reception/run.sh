#!/bin/bash
# Compile and run the local Reception (ws://127.0.0.1:8765/reception).
set -euo pipefail
cd "$(dirname "$0")"
bash build.sh
ERL=erl
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ERL="${BA_OTP_ROOT:-../../builds/intermediates/Windows/otp}/bin/erl.exe" ;;
esac
exec "$ERL" -noshell -noinput -pa ../../builds/Swarm/Reception/default/lib/*/ebin -eval '{ok, _} = application:ensure_all_started(reception, permanent)'
