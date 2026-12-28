"""Measure current gossip traffic and delivery on isolated local CLI Devices."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

from local_sntp import SntpServer

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/Swarm/Reception"))
import local_reception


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
    deadline = time.monotonic() + 30
    while not any(m["text"] == "before loss" for m in call(victim["name"], "snapshot")["messages"]):
        if time.monotonic() >= deadline:
            raise TimeoutError("Victim did not receive the pre-loss message")
        time.sleep(.2)
    killed = json.loads(run("kill", "device", "--devicename", victim["name"], "--yes"))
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


def trial(mode, count, seconds, home, port, clock, messages):
    cli = ROOT / "scripts/cli/beamaudio"
    settings = home / "settings.config"
    debug = mode == "neighbour"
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

    def send(name, text):
        request = json.dumps(dict(method="send", text=text))
        reply = json.loads(run("call", "device", "--devicename", name, "--request", request))
        assert not reply.get("error"), reply

    events = {}

    def read(name):
        events[name] = []
        totals = Counter()
        # One CLI process per recorder. Keep memory bounded by a single JSON page.
        args = [cli, "measure", "--devicename", name, "--read", "--all-pages", "--limit", "250"]
        with tempfile.TemporaryFile() as output:
            subprocess.run(args, env=env, cwd=ROOT, stdout=output, check=True, timeout=180)
            output.seek(0)
            for line in output:
                page = json.loads(line)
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
                    if topic == "chat" and messages:
                        if "fingerprint" not in value:
                            raise RuntimeError("Rebuild BEAM Audio for per-record gossip measurements")
                        events[name].append((value["fingerprint"], action, row["at_us"], value["copies"]))
                    totals[topic + "." + action] += value["copies"]
                    if action in ("published", "forwarded", "greeting"):
                        totals[topic + ".bytes"] += value["bytes"]
                        if action == "published":
                            totals[topic + ".reports"] += 1
        return totals

    try:
        print(mode, "starting", count, "Devices including Monitor", flush=True)
        run("monitor", "--createsession", "--reception", url, "--timeout", "60s")
        # Idle mode kills one Device to measure churn. Keep its VM isolated.
        placement = "separate" if mode == "idle" else "shared"
        run("devices", str(count-1), "--beamvm", placement, "--reception", url, "--timeout", "90s")
        graph = json.loads(run("monitor", "--output", "graph", "--until", "settled",
                               "--expect", str(count), "--wait", "90s"))["graph"]
        degrees = [len(d["neighbours"]) for d in graph["devices"].values()]
        status = json.loads(run("status", "--json"))
        assert len(status) == count and all(d["running"] and d["debug"] == debug for d in status)
        names = [d["name"] for d in status]
        print(mode, "settled, degree mean", sum(degrees)/count, "min", min(degrees), "max", max(degrees), flush=True)
        # The target is 4; no Device may hold more than twice that many neighbours.
        assert max(degrees) <= 8, Counter(degrees)
        with ThreadPoolExecutor(5) as pool:
            list(pool.map(lambda n: measure(n, "--start", "--sources", "network", "--interval", "1000"), names))
            start = time.time_ns() // 1000

            def publish(i):
                send(names[i % count], f"sample {i:06}")

            if mode == "forwarding":
                list(pool.map(publish, range(messages)))
            elif mode == "latency":
                for i in range(messages):
                    publish(i)
            print(mode, "recording for another", seconds, "s", flush=True)
            time.sleep(seconds)
            end = time.time_ns() // 1000
            list(pool.map(lambda n: measure(n, "--stop"), names))
            print(mode, "reading recorders", flush=True)
            rows = list(pool.map(read, names))
        total = sum(rows, Counter())
        result = dict(mode=mode, devices=count, seconds=(end-start)/1_000_000, target=4, names=names,
                      degree_histogram=dict(Counter(degrees)), mean_degree=sum(degrees)/count,
                      min_degree=min(degrees), max_degree=max(degrees),
                      totals=dict(total), per_device=rows)
        print(mode, dict(total), flush=True)
        if messages:
            result.update(events=events, messages=messages, grace_seconds=seconds)
        if mode == "forwarding":
            # A hypothetical flood on the initial undirected graph.
            result["estimated_full_copies"] = messages * (sum(degrees) - count + 1)
            result["actual_copies"] = total["chat.published"] + total["chat.forwarded"]
        if mode == "idle":
            result["churn"] = churn(run, status, graph, url)
        return result
    finally:
        run("kill", "device", "--all", "--yes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devices", type=int, default=50)
    parser.add_argument("--seconds", type=int, default=30)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--debug-off", dest="mode", action="store_const", const="idle",
                       help="Measure idle traffic, then test peer loss and a late join")
    modes.add_argument("--forwarding", dest="mode", action="store_const", const="forwarding",
                       help="Measure forwarding and estimate full flood copies on the initial graph")
    modes.add_argument("--latency", dest="mode", action="store_const", const="latency",
                       help="Measure delivery of ordinary chat across the local Devices")
    parser.add_argument("--messages", type=int, help="Publications for forwarding (70) or latency (100)")
    parser.set_defaults(mode="neighbour")
    args = parser.parse_args()
    defaults = {"forwarding": 70, "latency": 100}
    if args.messages is not None and (args.mode not in defaults or args.messages < 1):
        parser.error("--messages requires a positive count and --forwarding or --latency")
    if args.devices < 3 or args.seconds < 1:
        parser.error("Use at least three Devices and one second")
    messages = args.messages or defaults.get(args.mode, 0)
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
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix="ba-gossip-") as directory:
            result = trial(args.mode, args.devices, args.seconds, Path(directory), port, clock.port, messages)
        path = output / (args.mode + ".json")
        path.write_text(json.dumps(result, indent=2))
        if messages:
            from gossip_latency import analyse
            analyse(output, args.mode)
        else:
            assert not result["totals"].get("health.reports"), result["totals"]
            assert not result["totals"].get("chat.reports"), result["totals"]
        assert all(row.get("samples") for row in result["per_device"]), "missing network samples"
        if args.mode == "forwarding":
            print("Chat copies:", result["actual_copies"], "estimated full flood:", result["estimated_full_copies"])
        elif args.mode == "idle":
            assert not result["churn"]["failed"], result["churn"]
    finally:
        clock.close()
        reception.terminate()
        reception.wait(timeout=10)


if __name__ == "__main__":
    main()
