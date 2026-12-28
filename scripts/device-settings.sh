#!/bin/bash
# Write the settings a new Device starts from: the public master, then your own
# device.local.config if there is one (Git ignores it; a later entry wins).
set -euo pipefail
[ "$#" -ge 1 ] || { echo "Usage: device-settings.sh DESTINATION [LOCAL_SETTINGS]" >&2; exit 2; }
CONFIG=$(cd "$(dirname "$0")/../src/Swarm/base/configuration" && pwd)
LOCAL=${2:-$CONFIG/device.local.config}
mkdir -p "$(dirname "$1")"
cat "$CONFIG/system.device.config" > "$1"
if [ -f "$LOCAL" ]; then cat "$LOCAL" >> "$1"; fi
