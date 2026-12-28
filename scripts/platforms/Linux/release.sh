#!/usr/bin/env bash
# Portable Linux release. Deployment-specific launchers belong to the consumer.
set -euo pipefail
cd "$(dirname "$0")/../../.."
rebar3 compile
# relx takes Elixir's own applications from the build's lib folder.
python3 scripts/place-elixir-runtime.py
rebar3 release
REL=builds/intermediates/control/default/rel/ba_device
set -- "$REL"/lib/ba_device-*
install -D -m 644 scripts/platforms/Linux/device.config "$1/priv/release.config"
# The audio engine (Linux shell: no sound device), which carries the Devices'
# ICE and SRTP traffic. Needs OTP's erl_interface on PATH's OTP.
bash scripts/platforms/Linux/build-engine.sh
install -m 755 builds/Audio/ba_audio_engine builds/Audio/ba_synth builds/Audio/ba_analysis "$REL/bin/"
git rev-parse HEAD > "$REL/commit.txt"
# The web service (src/Apps/webapp) and its dependencies, for HTTP hosts
# when BA_WEB_PORT is set. They are on the same OTP as the release, not in it.
(cd src/Apps/webapp && rebar3 compile)
bash src/Apps/webapp/build-ui.sh
mkdir -p "$REL/assets"
cp builds/Apps/webapp/assets/* "$REL/assets/"
for lib in builds/Apps/webapp/default/lib/*; do
  mkdir -p "$REL/web/$(basename "$lib")"
  cp -R "$lib/ebin/." "$REL/web/$(basename "$lib")/ebin/"
done
OUT=builds/release
NAME=ba_device-linux-x86_64.tar.gz
rm -rf "$OUT" && mkdir -p "$OUT"
tar -czf "$OUT/$NAME" -C "$REL" .
(cd "$OUT" && sha256sum "$NAME" > "$NAME.sha256")
git rev-parse HEAD > "$OUT/commit.txt"
du -h "$OUT/$NAME"
