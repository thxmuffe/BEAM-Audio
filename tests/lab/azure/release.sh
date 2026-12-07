#!/usr/bin/env bash
# Build the Device release the Azure lab's Device VMs run: the core, its
# dependencies, Elixir's runtime and ERTS in one archive with bin/lab-device.
# Run on the platform it targets (CI uses Ubuntu 24.04 x86-64, like the VMs)
# with OTP, Elixir and rebar3 on PATH (tests/lab/azure/toolchain.sh).
set -euo pipefail
cd "$(dirname "$0")/../../.."
rebar3 compile
# relx takes Elixir's own applications from the build's lib folder.
python3 scripts/place-elixir-runtime.py
rebar3 release
REL=builds/intermediates/control/default/rel/ba_device
install -m 755 tests/lab/azure/lab-device "$REL/bin/lab-device"
mkdir -p "$REL/etc"
install -m 644 tests/lab/azure/ba-device.service "$REL/etc/ba-device.service"
install -m 755 tests/lab/azure/lab-host "$REL/bin/lab-host"
install -m 644 tests/lab/azure/status.py "$REL/bin/lab-resources"
install -m 644 tests/lab/azure/ba-lab-resources.service "$REL/etc/ba-lab-resources.service"
install -m 644 tests/lab/azure/ba-device@.service "$REL/etc/ba-device@.service"
install -m 644 tests/lab/azure/ba-lab-host.service "$REL/etc/ba-lab-host.service"
# The audio engine (Linux shell: no sound device), which carries the Devices'
# ICE and SRTP traffic. Needs OTP's erl_interface on PATH's OTP.
bash scripts/platforms/Linux/build-engine.sh
install -m 755 builds/CLI/ba_audio_engine "$REL/bin/ba_audio_engine"
git rev-parse HEAD > "$REL/commit.txt"
# The web service (src/webapp) and its dependencies, started by bin/lab-device
# when BA_WEB_PORT is set. They are on the same OTP as the release, not in it.
(cd src/webapp && rebar3 compile)
for lib in builds/webapp/default/lib/*; do
  mkdir -p "$REL/web/$(basename "$lib")"
  cp -R "$lib/ebin" "$REL/web/$(basename "$lib")/ebin"
done
OUT=builds/release
NAME=ba_device-linux-x86_64.tar.gz
rm -rf "$OUT" && mkdir -p "$OUT"
tar -czf "$OUT/$NAME" -C "$REL" .
(cd "$OUT" && sha256sum "$NAME" > "$NAME.sha256")
git rev-parse HEAD > "$OUT/commit.txt"
du -h "$OUT/$NAME"
