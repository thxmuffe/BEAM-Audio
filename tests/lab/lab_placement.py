"""Which lab Device runs on which host VM, and how host VMs are filled and emptied.

azure.py --devices N wants Azure-1 … Azure-N. Each host VM runs `lab-host`
(azure/lab-host), which starts the Device numbers it was given as long as memory
use stays under its limit and reports the rest as waiting. This module decides
the numbers each VM gets. It does no Azure or SSH itself: `ops` does (azure.py),
so tests can drive it with a fake.

ops.create(numbers) -> Host     a new host VM, told to run `numbers`
ops.set_target(host, numbers)   lab-host set
ops.status(host) -> dict        lab-host status
ops.delete(host)                remove the VM
ops.sleep(seconds)
"""
import importlib.machinery
import importlib.util
from pathlib import Path

_loader = importlib.machinery.SourceFileLoader("lab_host", str(Path(__file__).resolve().parent / "azure" / "lab-host"))
lab_host = importlib.util.module_from_spec(importlib.util.spec_from_loader("lab_host", _loader))
_loader.exec_module(lab_host)
parse_numbers, format_numbers = lab_host.parse_numbers, lab_host.format_numbers

POLL = 10          # seconds between status reads
STALLED = 3        # unchanged reads, with memory at the limit, before the rest is given up
TIMEOUT = 20 * 60  # seconds one VM may take to start its Devices


class Host:
    def __init__(self, name, ip, numbers=()):
        self.name, self.ip, self.numbers = name, ip, set(numbers)

    def __repr__(self):
        return f"{self.name}:{format_numbers(self.numbers) or '-'}"


def settle(ops, host):
    """Wait until the VM runs all its Devices, or is held at its memory limit with
    some waiting. Returns its status."""
    waited, last, same = 0, None, 0
    while True:
        status = ops.status(host)
        if not status.get("waiting"):
            return status
        up = status.get("up")
        same = same + 1 if up == last else 0
        last = up
        at_limit = status.get("memory_percent", 0) >= status.get("limit_percent", 65) - 1
        if same >= STALLED and (at_limit or status.get("error")):
            return status
        if waited >= TIMEOUT:
            raise RuntimeError(f"{host.name} did not start its Devices in {TIMEOUT // 60} minutes: {status}")
        ops.sleep(POLL)
        waited += POLL


def shrink(ops, hosts, count):
    """Drop every number above `count`, highest VMs first; a VM left with none is deleted,
    also one that had none already (an earlier run stopped before deleting it)."""
    for host in reversed(list(hosts)):
        keep = {n for n in host.numbers if n <= count}
        if keep and keep == host.numbers:
            continue
        if keep:
            ops.set_target(host, keep)
            host.numbers = keep
        else:
            ops.delete(host)
            hosts.remove(host)


def has_room(status):
    return not status.get("waiting") and status.get("memory_percent", 0) < status.get("limit_percent", 65)


def validate_limit(hosts, count, max_per_vm):
    if max_per_vm is None:
        return
    if max_per_vm < 1:
        raise ValueError("--max-per-vm must be at least 1")
    oversized = [f"{h.name} ({sum(n <= count for n in h.numbers)} Devices)"
                 for h in hosts if sum(n <= count for n in h.numbers) > max_per_vm]
    if oversized:
        raise RuntimeError(f"--max-per-vm {max_per_vm} would leave existing VMs over the limit: "
                           + ", ".join(oversized)
                           + ". Reduce the Device count first. Automatic migration of saved identities "
                             "between VMs is not supported; no placement changes made.")


def grow(ops, hosts, count, max_per_vm=None):
    """Fill existing room, then new VMs, respecting both the cap and memory limit."""
    missing = set(range(1, count + 1)) - {n for h in hosts for n in h.numbers}
    full = set()
    while missing:
        host = next((h for h in reversed(hosts) if h.name not in full
                     and (max_per_vm is None or len(h.numbers) < max_per_vm)
                     and has_room(ops.status(h))), None)
        slots = max_per_vm - len(host.numbers) if host and max_per_vm else max_per_vm
        batch = set(sorted(missing)[:slots])
        if host:
            ops.set_target(host, host.numbers | batch)
        else:
            host = ops.create(batch)
            hosts.append(host)
        wanted = host.numbers | batch
        held = set(parse_numbers(settle(ops, host).get("waiting", "")))
        if held:
            # Out of memory (or failing): keep what runs, the rest goes to the next VM.
            ops.set_target(host, wanted - held)
        if not wanted - held:
            raise RuntimeError(f"{host.name} could not run even one Device: {ops.status(host)}")
        host.numbers = wanted - held
        if held:
            full.add(host.name)
        missing = (missing - batch) | held


def set_count(ops, hosts, count, max_per_vm=None):
    validate_limit(hosts, count, max_per_vm)
    shrink(ops, hosts, count)
    grow(ops, hosts, count, max_per_vm)
    return hosts


def check_connected(ops, hosts, count, timeout=10 * 60):
    """Every Device in the Session with direct paths (two, fewer in a small lab).
    Returns the problems still there after `timeout`, as {number: text}."""
    need, waited = min(count - 1, 2), 0
    while True:
        problems = {}
        for host in hosts:
            devices = ops.status(host).get("devices", {})
            for n in sorted(host.numbers):
                view = devices.get(str(n))
                if view is None:
                    problems[n] = f"not running on {host.name}"
                elif view.get("state") != "authorized" or view.get("connected", 0) < need:
                    problems[n] = f"{host.name}: state {view.get('state')}, {view.get('connected', 0)} direct paths"
        if not problems or waited >= timeout:
            return problems
        ops.sleep(POLL)
        waited += POLL
