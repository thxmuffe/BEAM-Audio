"""This machine's CPU and memory and the test's Devices, as lines to print
between test steps. macOS: top(1), vm_stat(1), sysctl(8); Linux: /proc. The
Devices are the processes whose command line names the test's BA_CLI_HOME,
and everything they started (the audio engines)."""
import os
import re
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path

PRESSURE = {1: "normal", 2: "warning", 4: "critical"}


def output(*command):
    return subprocess.run(command, capture_output=True).stdout.decode(errors="replace")


def mac_line(top, vm_stat, memsize, pressure):
    """From top -l 2's last CPU line (the last second), vm_stat and sysctl: used is
    everything not free, as top counts it; compressed is what the compressor holds."""
    idle = re.findall(r"CPU usage: .*?([\d.]+)% idle", top)
    page = int(re.search(r"page size of (\d+) bytes", vm_stat)[1])
    pages = lambda name: int(re.search(rf"{name}:\s+(\d+)", vm_stat)[1]) * page
    used, compressed = memsize - pages("Pages free"), pages("Pages occupied by compressor")
    cpu = f"CPU {100 - float(idle[-1]):.0f}% · " if idle else ""
    return (f"Mac: {cpu}memory {used / 2**30:.1f}/{memsize / 2**30:.1f} GB ({compressed / 2**30:.1f} GB compressed)"
            f" · pressure {PRESSURE.get(pressure, pressure)}")


def machine():
    """'Mac: CPU 17% · memory 23.5/24.0 GB (6.0 GB compressed) · pressure warning' (takes a second)."""
    if sys.platform == "darwin":
        memsize, pressure = output("sysctl", "-n", "hw.memsize", "kern.memorystatus_vm_pressure_level").split()
        return mac_line(output("top", "-l", "2", "-s", "1", "-n", "0"), output("vm_stat"), int(memsize), int(pressure))
    try:
        mem = dict(line.split(":", 1) for line in Path("/proc/meminfo").read_text().splitlines())
        kib = lambda key: int(mem[key].split()[0]) * 1024
        return (f"machine: load {os.getloadavg()[0]:.1f} on {os.cpu_count()} CPUs · memory "
                f"{(kib('MemTotal') - kib('MemAvailable')) / 2**30:.1f}/{kib('MemTotal') / 2**30:.1f} GB")
    except (OSError, KeyError, ValueError):
        return ""


def cpu_seconds(text):
    """ps time: '[dd-][hh:]mm:ss[.ss]' in seconds."""
    days, _, clock = text.rpartition("-")
    seconds = 0.0
    for part in clock.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds + int(days or 0) * 86400


def tree(text, names, home):
    """From ps -o pid=,ppid=,rss=,time=,command= and {pid: executable name} (ucomm:
    a Device VM is started under the escript's name): the
    processes naming home and all below them."""
    rows, children = [], defaultdict(list)
    for line in text.splitlines():
        pid, ppid, rss, used, command = line.split(None, 4)
        row = {"pid": int(pid), "rss_kib": int(rss), "cpu_s": cpu_seconds(used), "command": command,
               "kind": os.path.basename(names.get(int(pid), command.split()[0]))}
        rows.append(row)
        children[int(ppid)].append(row)
    found = [row for row in rows if home in row["command"]]
    for row in found:
        found.extend(child for child in children[row["pid"]] if child not in found)
    return found


class Devices:
    """The test's Devices by kind: count, memory, and CPU since the previous line."""
    def __init__(self, home):
        self.home, self.previous, self.at = home, {}, None

    def line(self):
        names = dict((int(pid), name.strip()) for pid, name in
                     (line.split(None, 1) for line in output("ps", "-A", "-o", "pid=,ucomm=").splitlines() if line.strip()))
        rows, now = tree(output("ps", "-A", "-o", "pid=,ppid=,rss=,time=,command="), names, self.home), time.monotonic()
        seconds = now - self.at if self.at else None
        kinds = defaultdict(lambda: [0, 0, 0.0])
        for row in rows:
            kind = kinds[row["kind"]]
            kind[0] += 1
            kind[1] += row["rss_kib"]
            kind[2] += row["cpu_s"] - self.previous.get(row["pid"], 0)
        self.previous, self.at = {row["pid"]: row["cpu_s"] for row in rows}, now
        ranked = sorted(kinds.items(), key=lambda item: -item[1][1])[:3]
        return "Devices: " + " · ".join(
            f"{n} {name} {kib / 2**20:.1f} GB" + (f" {100 * cpu / seconds:.0f}%" if seconds else "")
            for name, (n, kib, cpu) in ranked) if ranked else ""
