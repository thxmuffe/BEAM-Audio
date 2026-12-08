#!/bin/sh
set -eu
cd "$(dirname "$0")"
export MIX_ENV=dev
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) MIX=mix.bat ;;
  *) MIX=mix ;;
esac
"$MIX" deps.get
"$MIX" compile --warnings-as-errors
