"""This machine's CPU and memory while a test runs, with no extra packages:
macOS through one long-running top(1) for CPU each second and vm_stat(1) and
sysctl(8) for exact memory and pressure every 2 s, Linux through /proc.
Elsewhere it reports nothing. Every process the test started (its whole
tree, from ps(1)) is also sampled every 2 s, and written to a path if given."""
import asyncio
import json
import os
import re
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path

def parse_top(line, load):
    """Update load from one line of macOS top -l 0: the CPU line. (Its PhysMem
    line rounds to whole gigabytes, so memory comes from vm_stat instead.)"""
    if cpu := re.match(r"CPU usage: .*?([\d.]+)% idle", line):
        load["cpu"] = 100 - float(cpu[1])


PRESSURE = {1: "normal", 2: "warning", 4: "critical"}


def parse_vm_stat(text, memsize, pressure, load):
    """Update load from macOS vm_stat and sysctl hw.memsize, kern.memorystatus_vm_pressure_level.
    Used is everything not free, as top counts it; compressed is what the compressor occupies."""
    page = int(re.search(r"page size of (\d+) bytes", text)[1])
    pages = lambda name: int(re.search(rf"{name}:\s+(\d+)", text)[1]) * page
    load["total"] = memsize
    load["used"], load["compressed"] = memsize - pages("Pages free"), pages("Pages occupied by compressor")
    load["pressure"] = PRESSURE.get(pressure, str(pressure))


def describe(load):
    """'Mac: CPU 98% · memory 21.4/24.0 GB (5.6 GB compressed)', the whole machine
    with every other app on it, or '' before a sample."""
    parts = []
    if "cpu" in load:
        parts.append(f"CPU {load['cpu']:.0f}%")
    if "total" in load:
        parts.append(f"memory {load['used'] / 2**30:.1f}/{load['total'] / 2**30:.1f} GB" +
                     (f" ({load['compressed'] / 2**30:.1f} GB compressed)" if load.get("compressed") else ""))
    if "pressure" in load:
        parts.append(f"pressure {load['pressure']}")
    machine = "Mac" if sys.platform == "darwin" else "machine"
    return f"{machine}: " + " · ".join(parts) if parts else ""


def descendants(rows, root):
    """The processes below root, from ps rows (pid, ppid, rss_kib, cpu, command)."""
    children = defaultdict(list)
    for row in rows:
        children[row["ppid"]].append(row)
    found, stack = [], [root]
    while stack:
        for row in children.pop(stack.pop(), []):
            found.append(row)
            stack.append(row["pid"])
    return found


def cpu_seconds(text):
    """ps time: '[dd-][hh:]mm:ss[.ss]' in seconds."""
    days, _, clock = text.rpartition("-")
    seconds = 0.0
    for part in clock.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds + int(days or 0) * 86400


def parse_ps(text):
    """Rows of ps -o pid=,ppid=,rss=,time=,comm=, with each process's CPU time so far."""
    rows = []
    for line in text.splitlines():
        pid, ppid, rss, cpu_time, command = line.split(None, 4)
        rows.append({"pid": int(pid), "ppid": int(ppid), "rss_kib": int(rss), "cpu_s": cpu_seconds(cpu_time),
                     "command": os.path.basename(command.strip())})
    return rows


def add_cpu(rows, previous, seconds):
    """Each row's CPU % over the last seconds, from the CPU time it used since
    the previous sample ({pid: cpu_s}); a new process counts from its start.
    (ps's own %cpu is an average that fades over about a minute.)"""
    for row in rows:
        row["cpu"] = round(100 * max(0, row["cpu_s"] - previous.get(row["pid"], 0)) / seconds, 1) if seconds else 0.0
    return {row["pid"]: row["cpu_s"] for row in rows}


def describe_tree(rows):
    """'128 beam.smp 9.6 GB 610% · 128 ba_audio_engine 2.4 GB 220%': largest kinds by memory."""
    kinds = defaultdict(lambda: [0, 0, 0.0])
    for row in rows:
        kind = kinds[row["command"]]
        kind[0] += 1
        kind[1] += row["rss_kib"]
        kind[2] += row["cpu"]
    ranked = sorted(kinds.items(), key=lambda item: -item[1][1])[:3]
    return " · ".join(f"{n} {name} {kib / 2**20:.1f} GB {cpu:.0f}%" for name, (n, kib, cpu) in ranked)


class MachineLoad:
    def __init__(self, processes=None):
        self.load, self.process, self.task, self.previous = {}, None, None, None
        self.processes, self.tree, self.sampler, self.reporter = processes, [], None, None
        self.vm_files = []  # Each Device's <id>.vm.jsonl, from the probe's vm_stats_follow.
        self.vms = ""  # Their newest samples, summed up by the sampler.
        self.paused = False  # While another line (the on-air counter) carries the load.

    async def start(self, every=None):
        """Sample from now on; with every (seconds), also print the load that often."""
        if sys.platform == "darwin":
            self.process = await asyncio.create_subprocess_exec(
                "top", "-l", "0", "-s", "1", "-n", "0", stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL)
            self.task = asyncio.create_task(self._read_top())
        if os.name == "posix":
            self.sampler = asyncio.create_task(self._sample())
        if every:
            self.reporter = asyncio.create_task(self._report(every))
        return self

    async def _report(self, every):
        started = time.monotonic()
        while True:
            await asyncio.sleep(every)
            if not self.paused:
                details = self.details()
                print(f"load {time.monotonic() - started:5.0f}s: {self.text()}" +
                      (f"\n    {details}" if details else ""), flush=True)

    async def _sample(self):
        previous, sampled = {}, None
        while True:
            previous, sampled = await asyncio.to_thread(self._sample_once, previous, sampled)
            await asyncio.sleep(2)

    def _sample_once(self, previous, sampled):
        """One sample, in a thread: with a malware scanner checking every file
        the Devices write (Microsoft Defender here), opening a file or starting
        ps can wait 20 s, and the test must not stop meanwhile."""
        if sys.platform == "darwin":
            memsize, pressure = output("sysctl", "-n", "hw.memsize", "kern.memorystatus_vm_pressure_level").split()
            parse_vm_stat(output("vm_stat"), int(memsize), int(pressure), self.load)
        rows = parse_ps(output("ps", "-A", "-o", "pid=,ppid=,rss=,time=,comm="))
        # The test itself (this Python) and every process below it.
        tree = [row for row in rows if row["pid"] == os.getpid()] + descendants(rows, os.getpid())
        now = time.monotonic()
        previous = add_cpu(tree, previous, now - sampled if sampled else 0)
        self.tree = tree
        self.vms = describe_vms([newest_line(path) for path in list(self.vm_files)])
        if self.processes:
            with self.processes.open("a", encoding="utf-8") as file:
                file.write(json.dumps({"at_ms": int(time.time() * 1000), "processes": tree}) + "\n")
        return previous, now

    async def _read_top(self):
        while line := await self.process.stdout.readline():
            parse_top(line.decode(errors="replace").strip(), self.load)

    def _read_proc(self):
        try:
            busy_idle = [int(v) for v in Path("/proc/stat").read_text().split("\n", 1)[0].split()[1:]]
            mem = dict(line.split(":", 1) for line in Path("/proc/meminfo").read_text().splitlines())
        except (OSError, ValueError):
            return
        total, idle = sum(busy_idle), busy_idle[3] + busy_idle[4]
        if self.previous and total > self.previous[0]:
            self.load["cpu"] = 100 * (1 - (idle - self.previous[1]) / (total - self.previous[0]))
        self.previous = (total, idle)
        kib = lambda key: int(mem[key].split()[0]) * 1024
        self.load["total"], self.load["used"] = kib("MemTotal"), kib("MemTotal") - kib("MemAvailable")

    def text(self):
        if sys.platform.startswith("linux"):
            self._read_proc()
        return describe(self.load)

    def details(self):
        """'test: ' and the test's own processes by kind and the Devices' VM statistics, or ''."""
        parts = " · ".join(part for part in (describe_tree(self.tree), self.vms) if part)
        return f"test: {parts}" if parts else ""

    def stop(self):
        if self.process and self.process.returncode is None:
            self.process.terminate()
        for task in (self.task, self.sampler, self.reporter):
            if task:
                task.cancel()


def output(*command):
    return subprocess.run(command, capture_output=True).stdout.decode(errors="replace")


def newest_line(path):
    """The last complete JSON line of a file another process appends to, or None."""
    try:
        with open(path, "rb") as file:
            file.seek(max(0, file.seek(0, 2) - 16384))
            lines = file.read().split(b"\n")[:-1]
        return json.loads(lines[-1]) if lines else None
    except (OSError, ValueError):
        return None


def describe_vms(samples):
    """'BEAM processes 210–530 · memory 38–95 MB · run queue ≤12' over the Devices' newest samples."""
    vms = [s["vm"] for s in samples if s]
    if not vms:
        return ""
    span = lambda key, scale=1: f"{min(v[key] for v in vms) / scale:.0f}–{max(v[key] for v in vms) / scale:.0f}"
    return (f"BEAM processes {span('process_count')} · memory {span('total', 2**20)} MB · "
            f"run queue ≤{max(v['run_queue'] for v in vms)}")
