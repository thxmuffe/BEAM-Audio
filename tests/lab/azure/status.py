"""Read-only VM diagnostics, sent by the controller through Azure Run Command."""
import base64
import gzip
import json
from pathlib import Path
import subprocess
import sys


def memory_percent():
    memory = {line.split(':', 1)[0]: int(line.split()[1])
              for line in Path('/proc/meminfo').read_text().splitlines() if ':' in line}
    return round(100 * (memory['MemTotal'] - memory['MemAvailable']) / memory['MemTotal'], 1)


def read_status(single_device=0):
    if not single_device:
        return json.loads(subprocess.check_output(["/usr/local/bin/lab-host", "status"], text=True))
    # The earlier one-Device-per-VM mode has no lab-host daemon.
    up = subprocess.run(["systemctl", "is-active", "--quiet", "ba-device.service"]).returncode == 0
    path = Path("/var/lib/ba-device/lab-status.json")
    view = json.loads(path.read_text()) if path.exists() else {}
    return {"up": str(single_device) if up else "", "waiting": "" if up else str(single_device),
            "devices": {str(single_device): view} if up else {},
            "memory_percent": memory_percent()}


def main(single_device=0):
    print("LAB_STATUS=" + base64.b64encode(gzip.compress(json.dumps(read_status(single_device)).encode())).decode())


if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
