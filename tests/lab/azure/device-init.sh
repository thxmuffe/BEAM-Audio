#!/bin/bash
# Runs once, as root, on each new lab Device VM (Azure Custom Script extension;
# azure.py --devices fills in the @...@ values). A new VM has no saved state:
# this makes a new identity, so every VM is a new Device. It finishes only when
# its Device sees the other new Devices, so the deployment succeeds only then.
set -euo pipefail
RELEASE_URL=@RELEASE_URL@
RELEASE_SHA256=@RELEASE_SHA256@
COUNT=@COUNT@
# The master settings plus the private additions (the lab's invitation), base64.
SETTINGS=@SETTINGS@
# Azure-1, Azure-2, …: the number in this VM's name (ba-dev-1, ba-dev-2, …).
vm=$(curl -fsS -H Metadata:true "http://169.254.169.254/metadata/instance/compute/name?api-version=2021-02-01&format=text")
name="Azure-${vm##*-}"
# This Device's web app listens on every address, open to anyone (the lab's
# firewall allows ports 8766-8999), on its own port per VM.
web_port=$((8765 + ${vm##*-}))
id ba-device > /dev/null 2>&1 || useradd --system --home-dir /var/lib/ba-device --shell /usr/sbin/nologin ba-device
install -d -m 700 -o ba-device -g ba-device /var/lib/ba-device
curl -fsSL --retry 5 "$RELEASE_URL" -o /tmp/ba_device.tar.gz
echo "$RELEASE_SHA256  /tmp/ba_device.tar.gz" | sha256sum -c -
rm -rf /opt/ba_device && mkdir -p /opt/ba_device
tar -xzf /tmp/ba_device.tar.gz -C /opt/ba_device && rm /tmp/ba_device.tar.gz
umask 077
# The master settings: the Device's defaults, read from here at every start.
echo "$SETTINGS" | base64 -d > /etc/ba-device-master.config
# It can hold the lab's invitation: readable by root and the Device only.
chown root:ba-device /etc/ba-device-master.config && chmod 640 /etc/ba-device-master.config
cat > /etc/ba-device.env <<ENV
BA_STATE_DIR=/var/lib/ba-device
BA_IDENTITY_SEED=$(openssl rand -hex 32 | tr a-f A-F)
BA_DEVICE_GIVEN_NAME=$name
BA_DEVICE_NAME=$name
BA_WEB_PORT=$web_port
BA_DEFAULT_SETTINGS=/etc/ba-device-master.config
HOME=/var/lib/ba-device
ENV
umask 022
cat > /etc/systemd/system/ba-device.service <<'UNIT'
[Unit]
Description=BEAM Audio lab Device
Wants=network-online.target
After=network-online.target

[Service]
User=ba-device
EnvironmentFile=/etc/ba-device.env
ExecStart=/opt/ba_device/bin/lab-device
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
# The front end is uploaded after deployment (azure-lab.py) into the folder the
# web app serves from.
install -d -m 755 -o ba-device -g ba-device /var/lib/ba-device/webapp
systemctl daemon-reload
systemctl enable --now ba-device.service
# This VM's SSH host key, for azure-lab.py to trust through Azure (the
# extension's output is read with the Azure CLI).
echo "HOSTKEY $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
echo "$name started; waiting until it sees the other $((COUNT - 1)) new Devices."
# Admitted, with a direct path when there are others, and recently heard from
# every other new Device (Azure-1 … Azure-COUNT). Its Device writes the status.
python3 - "$name" "$COUNT" <<'CHECK'
import json, sys, time
me, count = sys.argv[1], int(sys.argv[2])
want = {f"Azure-{i}" for i in range(1, count + 1)} - {me}
deadline, view, missing = time.monotonic() + 900, {}, sorted(want)
while time.monotonic() < deadline:
    try:
        with open("/var/lib/ba-device/lab-status.json") as status:
            view = json.load(status)
    except (OSError, ValueError):
        pass
    # Device names read "Linux | “Azure-2” | 1A2B3C4D" (a given name, in quotes).
    heard = {part.strip("“”") for name in view.get("heard", []) for part in name.split(" | ")}
    missing = sorted(want - heard)
    if view.get("state") == "authorized" and (not want or view.get("connected", 0) > 0) and not missing:
        print(f"{me} is in the Session and sees all {count} new Devices.")
        sys.exit(0)
    time.sleep(5)
print(f"{me} did not see every new Device in 15 minutes: state {view.get('state')}, "
      f"{view.get('connected', 0)} direct paths, missing {', '.join(missing) or 'none'}", file=sys.stderr)
sys.exit(1)
CHECK
