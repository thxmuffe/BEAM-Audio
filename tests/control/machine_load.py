"""Shared, one-second background resource diagnostics for local tests.

Host CPU is normalized to 0–100%; process CPU is per core and can exceed 100%.
Process RSS includes shared pages: it is not a physical-memory footprint.
"""
import ctypes
from datetime import datetime, timezone
from functools import lru_cache
import os
import re
import subprocess
import sys
import threading
import time
from collections import defaultdict
from pathlib import Path

PRESSURE = {1: "normal", 2: "warning", 4: "critical"}


def output(*command):
    return subprocess.run(command, capture_output=True, check=True, timeout=3).stdout.decode(errors="replace")


@lru_cache(maxsize=1)
def mach_source():
    # SDK mach/host_info.h: HOST_CPU_LOAD_INFO=3, four natural_t counters;
    # mach/machine.h: user, system, idle, nice. Keep one host port per process.
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    system.mach_host_self.restype = ctypes.c_uint
    return system, system.mach_host_self()


def cpu_times():
    """Cumulative CPU counters and the idle index, for interval deltas."""
    if sys.platform == "darwin":
        system, host = mach_source()
        values, count = (ctypes.c_uint * 4)(), ctypes.c_uint(4)
        if system.host_statistics(host, 3, values, ctypes.byref(count)):
            raise OSError("host_statistics failed")
        return list(values), 2
    if sys.platform == "win32":
        idle, kernel, user = ctypes.c_ulonglong(), ctypes.c_ulonglong(), ctypes.c_ulonglong()
        if not ctypes.windll.kernel32.GetSystemTimes(ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user)):
            raise OSError("GetSystemTimes failed")
        return [kernel.value - idle.value, user.value, idle.value], 2
    values = list(map(int, Path("/proc/stat").read_text().splitlines()[0].split()[1:9]))
    # I/O wait is idle; guest counters are already included in user/nice.
    return [sum(values) - values[3] - values[4], values[3] + values[4]], 1


def cpu_percent(before, after, idle, wrap=None):
    deltas = [(b - a) % wrap if wrap else b - a for a, b in zip(before, after)]
    total = sum(deltas)
    return 100 * (total - deltas[idle]) / total if total > 0 else None


def mac_line(cpu, vm_stat, memsize, pressure, compact=False):
    """Named VM counters, avoiding the misleading total-minus-free 'used' value.

    File-backed pages overlap active/inactive; these categories must not be added.
    Compressor is physical space occupied, not the uncompressed logical size.
    """
    page = int(re.search(r"page size of (\d+) bytes", vm_stat)[1])
    pages = lambda name: int(re.search(rf"{name}:\s+(\d+)", vm_stat)[1]) * page / 2**30
    if compact:
        return (f"CPU {cpu:.0f}% · pressure {PRESSURE.get(pressure, pressure)}"
                f" · active {pages('Pages active'):.1f}G · compressed {pages('Pages occupied by compressor'):.1f}G")
    return (f"Mac: CPU {cpu:.0f}% · RAM {memsize / 2**30:.1f} GiB · "
            f"VM active {pages('Pages active'):.1f}, inactive {pages('Pages inactive'):.1f}, "
            f"wired {pages('Pages wired down'):.1f}, compressor {pages('Pages occupied by compressor'):.1f}, "
            f"file-backed {pages('File-backed pages'):.1f}, free {pages('Pages free'):.1f} GiB"
            f" · pressure {PRESSURE.get(pressure, pressure)}")


def windows_memory():
    class Status(ctypes.Structure):
        _fields_ = [("length", ctypes.c_ulong), ("load", ctypes.c_ulong)] + [
            (name, ctypes.c_ulonglong) for name in ("total", "available", "page_total", "page_available",
                                                  "virtual_total", "virtual_available", "extended")]
    status = Status(length=ctypes.sizeof(Status))
    if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
        raise OSError("GlobalMemoryStatusEx failed")
    return status.total, status.available


class Machine:
    def __init__(self):
        self.previous, self.idle = cpu_times()
        self.compact, self.total_gib = None, None

    def line(self):
        current, idle = cpu_times()
        cpu = cpu_percent(self.previous, current, idle, 2**32 if sys.platform == "darwin" else None)
        self.previous = current
        if cpu is None:
            self.compact = None
            return "Host CPU unavailable: no counter delta"
        if sys.platform == "darwin":
            memsize, pressure = output("sysctl", "-n", "hw.memsize", "kern.memorystatus_vm_pressure_level").split()
            vm = output("vm_stat")
            self.total_gib = int(memsize) / 2**30
            self.compact = mac_line(cpu, vm, int(memsize), int(pressure), compact=True)
            return mac_line(cpu, vm, int(memsize), int(pressure))
        if sys.platform == "win32":
            total, available = windows_memory()
            self.total_gib = total / 2**30
            self.compact = f"CPU {cpu:.0f}% · in use {(total - available) / 2**30:.1f}G · available {available / 2**30:.1f}G"
            return (f"Windows: CPU {cpu:.0f}% · RAM in use {(total - available) / 2**30:.1f}/{total / 2**30:.1f} GiB"
                    f" · available {available / 2**30:.1f} GiB")
        mem = dict(line.split(":", 1) for line in Path("/proc/meminfo").read_text().splitlines())
        gib = lambda key: int(mem[key].split()[0]) / 2**20
        self.total_gib = gib('MemTotal')
        self.compact = f"CPU {cpu:.0f}% · available {gib('MemAvailable'):.1f}G · cached {gib('Cached'):.1f}G"
        return (f"Linux: CPU {cpu:.0f}% · RAM total {gib('MemTotal'):.1f} GiB"
                f" · available {gib('MemAvailable'):.1f} GiB · cached {gib('Cached'):.1f} GiB")


def cpu_seconds(text):
    """ps time: '[dd-][hh:]mm:ss[.ss]' in seconds."""
    days, _, clock = text.rpartition("-")
    seconds = 0.0
    for part in clock.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds + int(days or 0) * 86400


def tree(text, names, home=None, pid=None):
    """Select processes matching the test's state path or PID and all descendants."""
    rows, children = [], defaultdict(list)
    for line in text.splitlines():
        if not line.strip():
            continue
        process, parent, rss, used, command = line.split(None, 4)
        row = {"pid": int(process), "rss_kib": int(rss), "cpu_s": cpu_seconds(used), "command": command,
               "kind": os.path.basename(names.get(int(process), command.split()[0]))}
        rows.append(row)
        children[int(parent)].append(row)
    found = [row for row in rows if (home and home in row["command"]) or row["pid"] == pid]
    for row in found:
        found.extend(child for child in children[row["pid"]] if child not in found)
    return found


class Devices:
    def __init__(self, home=None, pid=None):
        self.home, self.pid, self.previous, self.at = home, pid, {}, None
        self.compact = ""

    def line(self):
        if sys.platform == "win32":
            return ""  # Host metrics only; no portable ps process-tree query here.
        names = dict((int(pid), name.strip()) for pid, name in
                     (line.split(None, 1) for line in output("ps", "-A", "-o", "pid=,ucomm=").splitlines() if line.strip()))
        rows, now = tree(output("ps", "-A", "-o", "pid=,ppid=,rss=,time=,command="), names,
                         self.home, self.pid), time.monotonic()
        seconds = now - self.at if self.at is not None else None
        kinds = defaultdict(lambda: [0, 0, 0.0, False])
        for row in rows:
            kind = kinds[row["kind"]]
            kind[0] += 1
            kind[1] += row["rss_kib"]
            # Never attribute a new process's entire lifetime CPU to this interval.
            if row["pid"] in self.previous:
                kind[2] += max(0, row["cpu_s"] - self.previous[row["pid"]])
            else:
                kind[3] = True
        self.previous, self.at = {row["pid"]: row["cpu_s"] for row in rows}, now
        ranked = sorted(kinds.items(), key=lambda item: -item[1][1])[:3]
        aliases = {"beam.smp": "beam", "ba_audio_engine": "audio"}
        self.compact = " · ".join(
            f"{aliases.get(name, name)}×{n} RSS {kib / 2**20:.2f}G CPU "
            + ("…" if pending or not seconds else f"{100 * cpu / seconds:.0f}%")
            for name, (n, kib, cpu, pending) in ranked
            if name not in {"inet_gethost", "erl_child_setup", "ps"} or cpu > 0)
        return "Test processes (summed RSS; shared pages may repeat): " + " · ".join(
            f"{n} {name} {kib / 2**20:.2f} GiB RSS"
            + (" CPU pending (new process baseline)" if pending or not seconds
               else f" CPU {100 * cpu / seconds:.0f}% (per core)")
            for name, (n, kib, cpu, pending) in ranked) if ranked else ""


class Sampler:
    """One shared background thread; never blocks test steps to take a sample.

    Use as a context manager. Output defaults to stderr, preserving JSON stdout.
    Console output is compact; log/record receive full diagnostic details.
    """
    def __init__(self, home=None, pid=None, emit=None, log=None, record=None):
        self.devices = Devices(home, pid if pid is not None else (None if home else os.getpid()))
        self.emit = emit or (lambda line: print(line, file=sys.stderr, flush=True))
        self.record = record
        self.log, self.lock, self.stop = log, threading.Lock(), threading.Event()
        self.thread = None

    def write(self, text, detail=None):
        now = datetime.now(timezone.utc)
        line = f"[resources {now.isoformat(timespec='milliseconds')}] {detail or text}"
        with self.lock:
            self.emit(f"{now:%H:%M:%S} {text}")
            if self.record:
                self.record(line)
            if self.log:
                with open(self.log, "a", encoding="utf-8") as file:
                    file.write(line + "\n")

    def _run(self):
        try:
            machine = Machine()
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            self.write(f"host sampling unavailable: {exc}")
            return
        processes = True
        try:
            self.devices.line()  # Baseline process CPU counters, not a reported sample.
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            self.write(f"process sampling unavailable: {exc}")
            processes = False
        previous = time.monotonic()
        header = False
        while not self.stop.wait(max(0, previous + 1 - time.monotonic())):
            now = time.monotonic()
            try:
                host = machine.line()
                details = self.devices.line() if processes else ""
                if not header:
                    ram = f" · RAM {machine.total_gib:.1f} GiB" if machine.total_gib is not None else ""
                    self.write("Resources: UTC, 1s samples, G=GiB" + ram
                               + "; host CPU 0–100%, process CPU per core; RSS sums may repeat shared pages; …=CPU baseline pending.")
                    header = True
                compact = machine.compact or host
                if processes and self.devices.compact:
                    compact += " | " + self.devices.compact
                if now - previous >= 1.5:
                    compact += f" · interval {now - previous:.1f}s"
                self.write(compact, f"interval {now - previous:.2f}s · {host}" + (" | " + details if details else ""))
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                self.write(f"sampling unavailable: {exc}")
                return
            previous = now

    def __enter__(self):
        # The repository runner already samples the whole child process tree.
        if not os.environ.get("BA_TEST_RESOURCE_SAMPLER"):
            self.thread = threading.Thread(target=self._run, name="test-resources", daemon=True)
            self.thread.start()
        return self

    def __exit__(self, *exc):
        self.stop.set()
        if self.thread:
            self.thread.join()
