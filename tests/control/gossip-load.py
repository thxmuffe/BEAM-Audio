"""Opt-in headless comparison of quiet audio reports. Run after rebar3 compile."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from local_sntp import SntpServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/Reception"))
import local_reception


def baseline(directory):
    # Same CLI, instrumentation and dependencies. Only the original chat publisher differs.
    launcher = directory / "scripts/cli/beamaudio"
    for relative in ("scripts/cli/beamaudio", "src/cli/beamaudio.escript"):
        (directory / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / relative, directory / relative)
    lib = Path("builds/intermediates/control/default/lib")
    target = directory / lib / "ba_device/ebin"
    shutil.copytree(ROOT / lib / "ba_device/ebin", target)
    for dependency in (ROOT / lib).iterdir():
        if dependency.name != "ba_device":
            (directory / lib / dependency.name).symlink_to(dependency)
    source = directory / "ba_chat.erl"
    source.write_bytes(subprocess.check_output(
        ["git", "show", "a1104d6:src/network/gossip/ba_chat.erl"], cwd=ROOT))
    subprocess.run(["erlc", "-o", target, source], check=True)
    return launcher


def trial(mode, count, seconds, home, port, clock):
    cli = baseline(home) if mode == "river" else ROOT / "scripts/cli/beamaudio"
    settings = home / "settings.config"
    settings.write_text('{debug,true}.\n{automation,#{choices => #{inspect => always}}}.\n'
                        '{runtime,#{neighbour_target => 4,audio_output => null,'
                        'clock_reference => {ntp,"127.0.0.1",%d}}}.\n' % clock)
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_TEST_LOOPBACK_ICE="1")
    url = f"ws://127.0.0.1:{port}/reception"

    def run(*args):
        p = subprocess.run([cli, *args], env=env, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if p.returncode:
            raise RuntimeError((args[:2], p.returncode, p.stderr[-350:]))
        return p.stdout

    def measure(name, *args):
        return json.loads(run("measure", "--devicename", name, *args))

    def read(name):
        after = 0
        totals = Counter()
        while True:
            page = measure(name, "--read", "--after", str(after), "--limit", "250")
            for row in page["records"]:
                if not start <= row["at_us"] < end:
                    continue
                value = row["value"]
                if row["name"] == "network.send":
                    totals["envelopes"] += 1
                    totals["envelope_bytes"] += value["bytes"]
                if row["name"] != "gossip.record":
                    continue
                topic = value["topic"]
                action = value["action"]
                totals[topic + "." + action] += value["copies"]
                if action in ("published", "forwarded", "greeting"):
                    totals[topic + ".bytes"] += value["bytes"]
                    if action == "published":
                        totals[topic + ".reports"] += 1
            if page["eof"]:
                return totals
            after = page["next"]

    try:
        print(mode, "starting", count, "Devices including Monitor", flush=True)
        run("monitor", "--createsession", "--reception", url, "--timeout", "60s")
        run("devices", str(count-1), "--reception", url, "--timeout", "90s")
        graph = json.loads(run("monitor", "--output", "graph", "--until", "settled",
                               "--expect", str(count), "--wait", "90s"))["graph"]
        degrees = [len(d["neighbours"]) for d in graph["devices"].values()]
        status = json.loads(run("status", "--json"))
        assert len(status) == count and all(d["running"] and d["debug"] for d in status)
        names = [d["name"] for d in status]
        print(mode, "settled, mean degree", sum(degrees)/count, flush=True)
        with ThreadPoolExecutor(5) as pool:
            list(pool.map(lambda n: measure(n, "--start", "--sources", "network", "--interval", "1000"), names))
            start = time.time_ns() // 1000
            end = start + seconds * 1000000
            print(mode, "recording", seconds, "s", flush=True)
            time.sleep(seconds)
            list(pool.map(lambda n: measure(n, "--stop"), names))
            print(mode, "reading recorders", flush=True)
            rows = list(pool.map(read, names))
        total = sum(rows, Counter())
        result = dict(mode=mode, devices=count, seconds=seconds, target=4,
                      degree_histogram=dict(Counter(degrees)), mean_degree=sum(degrees)/count,
                      totals=dict(total), per_device=rows)
        print(mode, dict(total), flush=True)
        return result
    finally:
        run("kill", "device", "--all")


def compare(output):
    results = {}
    for mode, topic in [("neighbour", "health"), ("river", "chat")]:
        data = json.loads((output / (mode + ".json")).read_text())
        totals = data["totals"]
        reports = totals[topic + ".reports"]
        assert all(row.get(topic + ".reports", 0) for row in data["per_device"]), "missing publisher"
        assert all(row.get(topic + ".received", 0) for row in data["per_device"]), "silent receiver"
        if mode == "neighbour":
            assert not totals.get("health.forwarded") and not totals.get("health.greeting")
        results[mode] = {key: totals[key] / reports for key in ("envelopes", "envelope_bytes")}
    savings = {key: round(100 * (1 - results["neighbour"][key] / old), 2)
               for key, old in results["river"].items()}
    print("Reduction per report (%)", savings)
    (output / "comparison.json").write_text(json.dumps(
        dict(per_report=results, reduction_percent=savings), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devices", type=int, default=50)
    parser.add_argument("--seconds", type=int, default=30)
    args = parser.parse_args()
    if args.devices < 3 or args.seconds < 15:
        parser.error("Use at least three Devices and 15 seconds")
    artifacts = ROOT / "builds/test-artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="gossip-load-", dir=artifacts))
    print(output, flush=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    reception = local_reception.start_reception(port)
    clock = SntpServer()
    try:
        for mode in ("neighbour", "river"):
            with tempfile.TemporaryDirectory(prefix="ba-gossip-") as directory:
                result = trial(mode, args.devices, args.seconds, Path(directory), port, clock.port)
                (output / (mode + ".json")).write_text(json.dumps(result, indent=2))
        compare(output)
    finally:
        clock.close()
        reception.terminate()
        reception.wait(timeout=10)


if __name__ == "__main__":
    main()
