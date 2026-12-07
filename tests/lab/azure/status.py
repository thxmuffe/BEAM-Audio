"""Read-only VM diagnostics, sent by the controller through Azure Run Command."""
import base64
from collections import deque
from datetime import datetime, timezone
import gzip
import json
import os
from pathlib import Path
import subprocess
import sys
import time

HISTORY = Path("/var/lib/ba-lab/resources.json")


def memory_percent():
    memory = {line.split(':', 1)[0]: int(line.split()[1])
              for line in Path('/proc/meminfo').read_text().splitlines() if ':' in line}
    return round(100 * (memory['MemTotal'] - memory['MemAvailable']) / memory['MemTotal'], 1)


def sample_forever(path=HISTORY):
    """Independent of Device operations; one-second deltas, bounded recent history.

    Every sample also goes to stdout (systemd journal), preserving the full run.
    """
    samples = deque(maxlen=60)
    path.parent.mkdir(parents=True, exist_ok=True)
    before, previous_at = cpu_times(), time.monotonic()
    deadline = previous_at + 1
    while True:
        time.sleep(max(0, deadline - time.monotonic()))
        after, now = cpu_times(), time.monotonic()
        # Record actual interval length: an overloaded VM may miss its deadline.
        stamp = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
        cpu, memory = cpu_percent(before, after), memory_percent()
        samples.append([stamp, round(now - previous_at, 3), cpu, memory])
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(list(samples)))
        temporary.replace(path)
        print(f"{stamp} CPU {cpu:.1f} %, memory {memory:.1f} %, interval {now - previous_at:.3f}s", flush=True)
        before, previous_at, deadline = after, now, now + 1


def resource_history(path=HISTORY):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return []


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
    return {"up": str(single_device) if up else "", "waiting": "" if up else str(single_device),
            "devices": {str(single_device): view} if up else {},
            "memory_percent": memory_percent()}


def main(single_device=0):
    status = read_status(single_device)
    before = cpu_times()
    time.sleep(1)
    status.update(cpu_percent=cpu_percent(before, cpu_times()), cpu_count=os.cpu_count(),
                  load_average=list(os.getloadavg()), resource_samples=resource_history())
    def pack():
        return base64.b64encode(gzip.compress(json.dumps(status).encode())).decode()
    packed = pack()
    # Azure Run Command returns only the last 4 KiB, including its wrapper.
    # Device state takes precedence; the full sample log remains in the journal.
    while len(packed) > 3000 and status["resource_samples"]:
        status["resource_samples"].pop(0)
        status["resource_samples_omitted"] = status.get("resource_samples_omitted", 0) + 1
        packed = pack()
    print("LAB_STATUS=" + packed)


if __name__ == "__main__":
    if sys.argv[1:] == ["--sample"]:
        sample_forever()
    else:
        main(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
