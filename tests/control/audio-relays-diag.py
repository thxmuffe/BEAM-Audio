"""Compare two independent broadcasters on sparse and default neighbourhoods."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import socket
from statistics import mean
import subprocess
import sys
import tempfile
import time

from local_sntp import SntpServer

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
import local_reception

COUNT = 16
PUBLISHERS = ("device-1", f"device-{COUNT}")


def trial(home, output, target, url, clock):
    config = home / "device.config"
    # Omit the target for the product run so this checks the actual default.
    override = "neighbour_target => 4," if target == 4 else ""
    config.write_text('{runtime,#{' + override + 'broadcast_capture_source => <<"tone">>,audio_output => null,'
                      f'clock_reference => {{ntp,"127.0.0.1",{clock}}}}}}}.\n')
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(config),
               BA_TEST_LOOPBACK_ICE="1")

    def run(*args):
        reply = subprocess.run([ROOT / "scripts/cli/beamaudio", *args], env=env, cwd=ROOT,
                               capture_output=True, text=True, timeout=130)
        if reply.returncode:
            raise RuntimeError(args, reply.stderr[-500:], reply.stdout[-300:])
        return json.loads(reply.stdout)

    def call(name, method):
        row = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method)))
        return row.get("result", row)

    def inspect(name):
        snapshot = call(name, "snapshot")
        assert snapshot["session"]["neighbour_search"]["target"] == target
        return dict(name=name, device=snapshot["device"], policy=snapshot["clock"]["offset_policy"],
                    speakers=call(name, "audio_streams")["speakers"])

    def graph(stage):
        g = run("monitor", "--output", "graph", "--wait", "5s")
        (output / f"{target}-{stage}.json").write_text(json.dumps(g))
        assert len(g["devices"]) == COUNT + 1 and not g["coverage"]["missing"]
        return g

    try:
        print("Starting target", target, flush=True)
        run("monitor", "--createsession", "--reception", url, "--timeout", "60s")
        run("devices", str(COUNT), "--enable", "speaker", "--reception", url, "--timeout", "90s")
        run("monitor", "--output", "graph", "--until", "settled", "--expect", str(COUNT+1), "--wait", "90s")
        for name in PUBLISHERS:
            run("control", "--devicename", name, "--onair", "true", "--timeout", "60s")
        print("Both broadcasters on air", flush=True)
        time.sleep(8)
        before = graph("before")
        with ThreadPoolExecutor(4) as pool:
            rows = list(pool.map(inspect, [f"device-{i}" for i in range(1, COUNT+1)]))
        (output / f"{target}-paths.json").write_text(json.dumps(rows, indent=2))
        for r in rows:
            if r["name"] not in PUBLISHERS and len(r["speakers"]) != 2:
                snap = call(r["name"], "snapshot")
                (output / f"{target}-missing-{r['name']}.json").write_text(json.dumps(snap, indent=2))
                print("MISSING", r["name"], flush=True)
        time.sleep(5)
        after = graph("after")
        return summarise(before, after, rows)
    finally:
        run("kill", "device", "--all")


def main():
    artifacts = ROOT / "builds/test-artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="audio-relays-", dir=artifacts))
    print(output, flush=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    reception = local_reception.start_reception(port)
    clock = SntpServer()
    try:
        for target in (7,):
            with tempfile.TemporaryDirectory() as home:
                summary = trial(Path(home), output, target, f"ws://127.0.0.1:{port}/reception", clock.port)
                print(target, summary, flush=True)
                (output / f"{target}-summary.json").write_text(json.dumps(summary, indent=2))
    finally:
        clock.close()
        reception.terminate()
        reception.wait(timeout=10)


def summarise(before, after, rows):
    nodes = after["devices"]
    sources = {r["device"] for r in rows if r["name"] in PUBLISHERS}
    streams = {c["ssrc"]: src for src in sources for c in nodes[src]["audio"]["captures"]}
    assert len(streams) == 2 and set(streams.values()) == sources, streams
    relays, delays, errors = [], [], Counter()
    for r in rows:
        if r["device"] in sources:
            continue
        assert {s["ssrc"] for s in r["speakers"]} == set(streams), r["name"]
        delays.append(r["policy"]["measured_ms"])
        for s in r["speakers"]:
            path, = [p["path"] for p in s["inputs"] if p["conn"] == s["source_conn"]]
            assert path[0] == streams[s["ssrc"]] and path[-1] == s["source_peer"]
            assert len(set(path)) == len(path) and r["device"] not in path
            relays.append(len(path)-1)
            def speaker(graph):
                return next(x for x in graph["devices"][r["device"]]["audio"]["speakers"]
                            if x["ssrc"] == s["ssrc"])
            first, last = speaker(before), speaker(after)
            assert last["packets"] > first["packets"] and last["longest_run_ms"] >= 1000
            for key in ("late", "missing_frames", "jumps", "primary_changes"):
                assert last[key] >= first[key]
                errors[key] += last[key] - first[key]

    def sends(g):
        return {e["attempt"]: e["audio_sent"] for e in g["stream_graph"]["edges"] if e["provider_endpoint"]}

    start, end = sends(before), sends(after)
    assert start.keys() == end.keys(), "connections changed during measurement"
    rates = Counter()
    for e in after["stream_graph"]["edges"]:
        if not e["provider_endpoint"]:
            continue
        provider, key = e["provider"], e["attempt"]
        src = streams[e["provider_endpoint"]["ssrc"]]
        seconds = (nodes[provider]["at_us"] - before["devices"][provider]["at_us"]) / 1e6
        assert seconds > 0 and end[key] >= start[key]
        rates[provider, src] += (end[key] - start[key]) / seconds
    uploads = [round(rates[src, src]) for src in sorted(sources)]
    assert all(uploads) and len(relays) == 2 * (COUNT - 2)
    return dict(mean_degree=round(mean(len(d["neighbours"]) for d in nodes.values()), 2),
                streams=len(relays), mean_relays=round(mean(relays), 2), max_relays=max(relays),
                source_packets_per_second=uploads,
                relay_packets_per_second=round(sum(v for (p,s),v in rates.items() if p != s)),
                mean_measured_ms=mean(delays), **errors)


if __name__ == "__main__":
    main()
