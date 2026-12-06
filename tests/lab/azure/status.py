"""Read-only VM diagnostics, sent by the controller through Azure Run Command."""
import base64
import gzip
import json
import os
from pathlib import Path
import subprocess
import sys
import time


def cpu_times(path="/proc/stat"):
    # guest/guest_nice are already included in user/nice; do not count twice.
    values = list(map(int, Path(path).read_text().splitlines()[0].split()[1:9]))
    return sum(values), values[3] + values[4]  # idle includes I/O wait


def cpu_percent(before, after):
    total, idle = after[0] - before[0], after[1] - before[1]
    return round(100 * (total - idle) / total, 1) if total > 0 else 0.0


def read_status(single_device=0):
    if not single_device:
        return json.loads(subprocess.check_output(["/usr/local/bin/lab-host", "status"], text=True))
    # The earlier one-Device-per-VM mode has no lab-host daemon.
    up = subprocess.run(["systemctl", "is-active", "--quiet", "ba-device.service"]).returncode == 0
    path = Path("/var/lib/ba-device/lab-status.json")
    view = json.loads(path.read_text()) if path.exists() else {}
    memory = {line.split(':', 1)[0]: int(line.split()[1])
              for line in Path('/proc/meminfo').read_text().splitlines() if ':' in line}
    return {"up": str(single_device) if up else "", "waiting": "" if up else str(single_device),
            "devices": {str(single_device): view} if up else {},
            "memory_percent": round(100 * (memory['MemTotal'] - memory['MemAvailable']) / memory['MemTotal'], 1)}


def main(single_device=0):
    status = read_status(single_device)
    before = cpu_times()
    time.sleep(1)
    status.update(cpu_percent=cpu_percent(before, cpu_times()), cpu_count=os.cpu_count(),
                  load_average=list(os.getloadavg()))
    packed = base64.b64encode(gzip.compress(json.dumps(status).encode())).decode()
    print("LAB_STATUS=" + packed)


if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
