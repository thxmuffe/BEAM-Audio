#!/bin/bash
# Runs once, as root, on each new lab Device VM (Azure Custom Script extension;
# azure.py --devices fills in the @...@ values). A new VM has no saved state:
# this makes a new identity, so every VM is a new Device. It finishes only when
# its Device has direct paths to other Devices, so the deployment succeeds only then.
set -euo pipefail
RELEASE_URL=@RELEASE_URL@
RELEASE_SHA256=@RELEASE_SHA256@
COUNT=@COUNT@
# Empty: this VM runs one Device (Azure-<its number>). Otherwise the Device
# numbers this VM runs, e.g. 1-38: lab-host starts them as memory allows.
NUMBERS=@NUMBERS@
# The Devices are named <LAB_NAME>-<number>: Azure, or the region when it is not the default one.
LAB_NAME=@LAB_NAME@
# The master settings plus the private additions (the lab's invitation), base64.
SETTINGS=@SETTINGS@
# Azure-1, Azure-2, …: the number in this VM's name (ba-dev-1, ba-dev-2, …).
vm=$(curl -fsS -H Metadata:true "http://169.254.169.254/metadata/instance/compute/name?api-version=2021-02-01&format=text")
name="$LAB_NAME-${vm##*-}"
# This Device's web app listens on every address, open to anyone (the lab's
# firewall allows HTTP port 80). Each VM already has its own public IP.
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
# Independent of Device activity, including startup and memory-admission waits.
if [ -f /opt/ba_device/etc/ba-lab-resources.service ]; then
  install -m 644 /opt/ba_device/etc/ba-lab-resources.service /etc/systemd/system/ba-lab-resources.service
  systemctl daemon-reload
  systemctl enable --now ba-lab-resources.service
else
  echo "No background resource sampler in this release; publish a newer lab release to enable it."
fi
if [ -z "$NUMBERS" ]; then
  cat > /etc/ba-device.env <<ENV
BA_STATE_DIR=/var/lib/ba-device
BA_IDENTITY_SEED=$(openssl rand -hex 32 | tr a-f A-F)
BA_DEVICE_GIVEN_NAME=$name
BA_DEVICE_NAME=$name
BA_WEB_PORT=80
BA_DEFAULT_SETTINGS=/etc/ba-device-master.config
HOME=/var/lib/ba-device
ENV
  umask 022
  install -m 644 /opt/ba_device/etc/ba-device.service /etc/systemd/system/ba-device.service
  # The front end is uploaded after deployment (azure-lab.py) into the folder the
  # web app serves from.
  install -d -m 755 -o ba-device -g ba-device /var/lib/ba-device/webapp
  systemctl daemon-reload
  systemctl enable --now ba-device.service
else
  cat > /etc/ba-device.env <<ENV
BA_LAB_NAME=$LAB_NAME
BA_DEFAULT_SETTINGS=/etc/ba-device-master.config
HOME=/var/lib/ba-device
ENV
  umask 022
  install -m 644 /opt/ba_device/etc/ba-device@.service /etc/systemd/system/ba-device@.service
  install -m 644 /opt/ba_device/etc/ba-lab-host.service /etc/systemd/system/ba-lab-host.service
  ln -sf /opt/ba_device/bin/lab-host /usr/local/bin/lab-host
  # The front end (uploaded later) is shared by every Device on this VM.
  install -d -m 755 -o ba-device -g ba-device /var/lib/ba-device/webapp
  install -d -m 755 /var/lib/ba-lab
  lab-host set "$NUMBERS"
  systemctl daemon-reload
  systemctl enable --now ba-lab-host.service
fi
# This VM's SSH host key, for azure-lab.py to trust through Azure (the
# extension's output is read with the Azure CLI).
echo "HOSTKEY $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
if [ -n "$NUMBERS" ]; then
  # Several Devices: they start one by one as memory allows, so azure-lab.py
  # reads `lab-host status` and the Devices' own status files instead.
  echo "$vm started lab-host for Devices $NUMBERS."
  exit 0
fi
echo "$name started; waiting until it is in the Session with neighbours."
# Admitted, with direct paths to up to two other Devices: a Device keeps only a few
# neighbours (not all of N), so this is as much as it can be asked to see. Its
# Device writes the status.
python3 - "$name" "$COUNT" <<'CHECK'
import json, sys, time
me, count = sys.argv[1], int(sys.argv[2])
need = min(count - 1, 2)
deadline, view = time.monotonic() + 900, {}
while time.monotonic() < deadline:
    try:
        with open("/var/lib/ba-device/lab-status.json") as status:
            view = json.load(status)
    except (OSError, ValueError):
        pass
    if view.get("state") == "authorized" and view.get("connected", 0) >= need:
        print(f"{me} is in the Session with {view.get('connected', 0)} direct paths.")
        sys.exit(0)
    time.sleep(5)
print(f"{me} was not connected in 15 minutes: state {view.get('state')}, "
      f"{view.get('connected', 0)} direct paths, needs {need}", file=sys.stderr)
sys.exit(1)
CHECK
