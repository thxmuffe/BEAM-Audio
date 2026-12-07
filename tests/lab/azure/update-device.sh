#!/bin/bash
# Normal in-place release deployment, invoked by azure-lab.py --update.
# Identity, master settings, Device state and public IPs stay on the same VM.
set -euo pipefail
RELEASE_URL=@RELEASE_URL@
RELEASE_SHA256=@RELEASE_SHA256@
REVISION=@REVISION@
stage=$(mktemp -d /opt/ba-device-update.XXXXXX)
trap 'rm -rf "$stage"' EXIT
curl -fsSL --retry 5 "$RELEASE_URL" -o "$stage/release.tar.gz"
echo "$RELEASE_SHA256  $stage/release.tar.gz" | sha256sum -c -
mkdir "$stage/release"
tar -xzf "$stage/release.tar.gz" -C "$stage/release"
test -x "$stage/release/bin/lab-device"
test -f "$stage/release/etc/ba-device.service"
test "$(cat "$stage/release/commit.txt")" = "$REVISION"
test -f /etc/ba-device.env
systemctl stop ba-lab-resources.service 2>/dev/null || true
systemctl stop ba-device.service
# Only the application release is replaced. Keep the prior release for diagnosis.
rm -rf /opt/ba_device.previous
mv /opt/ba_device /opt/ba_device.previous
mv "$stage/release" /opt/ba_device
python3 - <<'PORT'
from pathlib import Path
p = Path('/etc/ba-device.env')
lines = [line for line in p.read_text().splitlines() if not line.startswith('BA_WEB_PORT=')]
p.write_text('\n'.join(lines + ['BA_WEB_PORT=80']) + '\n')
PORT
install -m 644 /opt/ba_device/etc/ba-device.service /etc/systemd/system/ba-device.service
install -m 644 /opt/ba_device/etc/ba-lab-resources.service /etc/systemd/system/ba-lab-resources.service
systemctl daemon-reload
systemctl enable --now ba-lab-resources.service
systemctl start ba-device.service
curl -fsS --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1/api/session >/dev/null
echo "UPDATED_COMMIT=$REVISION"
