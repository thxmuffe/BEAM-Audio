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


def churn(run, status, graph, url):
    """Lose a highly connected peer, then check live and replayed chat."""
    peers = [d for d in status if not d["name"].startswith("ba-monitor-")]
    degree = lambda d: len(graph["devices"][d["id"]]["neighbours"])
    victim = max(peers, key=degree)
    sender = next(d["name"] for d in peers if d != victim)

    def call(name, method, **fields):
        response = json.loads(run("call", "device", "--devicename", name, "--request",
                                  json.dumps(dict(method=method, **fields))))
        assert not response.get("error"), (name, method, response.get("error"))
        return response

    def delivered(name):
        texts = [m["text"] for m in call(name, "snapshot")["messages"]]
        return all(texts.count(marker) == 1 for marker in ("before loss", "after loss", "after join"))

    call(sender, "send", text="before loss")
    time.sleep(2)
    killed = json.loads(run("kill", "device", "--devicename", victim["name"]))
    assert len(killed) == 1 and killed[0]["state"] == "killed"
    call(sender, "send", text="after loss")
    run("devices", "1", "--prefix", "replacement", "--reception", url, "--timeout", "60s")
    active = [d["name"] for d in json.loads(run("status", "--json")) if d["running"]]
    assert len(active) == len(status) and victim["name"] not in active
    newcomer, = set(active) - {d["name"] for d in status}
    call(newcomer, "send", text="after join")
    pending = active
    deadline = time.monotonic() + 60
    with ThreadPoolExecutor(5) as pool:
        while pending and time.monotonic() < deadline:
            time.sleep(1)
            pending = [n for n, ok in zip(pending, pool.map(delivered, pending)) if not ok]
    print("Lost peer with", degree(victim), "links. Missing or duplicate chat:", pending, flush=True)
    return dict(lost_degree=degree(victim), checked=len(active), failed=pending)


def trial(mode, count, seconds, home, port, clock):
    cli = baseline(home) if mode == "river" else ROOT / "scripts/cli/beamaudio"
    settings = home / "settings.config"
    debug = mode != "idle"
    settings.write_text('{debug,%s}.\n{automation,#{choices => #{inspect => always}}}.\n'
                        '{runtime,#{neighbour_target => 4,audio_output => null,'
                        'clock_reference => {ntp,"127.0.0.1",%d}}}.\n' % (str(debug).lower(), clock))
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
                if row["name"] == "sample" and isinstance(value.get("network"), dict):
                    totals["samples"] += 1
                if row["name"] == "network.send":
                    totals["envelopes"] += 1
                    totals["envelope_bytes"] += value["bytes"]
                if row["name"] == "gossip.repair":
                    totals["repair." + value["kind"]] += 1
                    totals["repair.bytes"] += value["bytes"]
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
        assert len(status) == count and all(d["running"] and d["debug"] == debug for d in status)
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
        if mode == "idle":
            assert all(row["samples"] for row in rows) and not total["health.reports"]
            result["churn"] = churn(run, status, graph, url)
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
    parser.add_argument("--debug-off", action="store_true", help="Measure idle traffic, then test peer loss and a late join")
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
        for mode in (("idle",) if args.debug_off else ("neighbour", "river")):
            with tempfile.TemporaryDirectory(prefix="ba-gossip-") as directory:
                result = trial(mode, args.devices, args.seconds, Path(directory), port, clock.port)
                (output / (mode + ".json")).write_text(json.dumps(result, indent=2))
        if args.debug_off:
            assert not result["churn"]["failed"], result["churn"]
        else:
            compare(output)
    finally:
        clock.close()
        reception.terminate()
        reception.wait(timeout=10)


if __name__ == "__main__":
    main()
