"""Paired local silent recovery checks. Population includes the Monitor."""
import argparse
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import tempfile
import time

load = runpy.run_path(str(Path(__file__).with_name("session-load.py")))
ROOT = load["ROOT"]


def reception_counts(path):
    token = str(time.monotonic_ns())
    path.with_suffix(".request").write_text(token)
    for _ in range(100):
        if path.exists():
            stamp, *values = path.read_text().split()
            if stamp == token:
                return dict(zip(("lookup", "send", "other"), map(int, values)))
        time.sleep(.025)
    raise RuntimeError("Reception counter unavailable")


def traffic(graph, previous):
    # A departing Device's final counters cannot be read. Compare surviving
    # counters only, plus newly started Devices during growth.
    totals = dict(sent_bytes=0, spare_records=0, spare_bytes=0)
    for peer, row in graph.items():
        old = previous.get(peer)
        now = row["gossip_transport"]
        if old and old["gossip_transport"]["started_at_ms"] != now["started_at_ms"]:
            old = None
        for sign, sample in ((1, row), (-1, old)):
            if sample:
                n, size = sample["gossip_kinds"].get("spares", {}).get("received", [0, 0])
                totals["sent_bytes"] += sign * sample["gossip_transport"]["sent_bytes"]
                totals["spare_records"] += sign * n
                totals["spare_bytes"] += sign * size
    return totals


def trial(args, exchange, home, output):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    url = f"ws://127.0.0.1:{port}/reception"
    counts = home / "counts"
    server = load["local_reception"].start_reception(port, counts)
    sntp = load["SntpServer"]()
    settings = home / "session-load.config"
    env = dict(os.environ, BA_CLI_HOME=str(home), BA_DEFAULT_SETTINGS=str(settings),
               BA_TEST_LOOPBACK_ICE="1", BA_LOCAL_IP="127.0.0.1")
    wait = f"{args.wait}s"

    def cli(*command):
        done = subprocess.run([load["BEAMAUDIO"], *command], env=env, text=True,
                              capture_output=True, timeout=args.wait + 90)
        if done.returncode:
            print(done.stderr[:300], flush=True)
            if "--until" not in command:
                raise RuntimeError(f"{command[0]} failed")
        return json.loads(done.stdout)

    try:
        load["write_local_settings"](settings, sntp.port, True, exchange)
        before = reception_counts(counts)
        cli("monitor", "--createsession", "--reception", url, "--timeout", wait)
        previous = {}
        for phase, total in [("join", args.total), ("warm", args.total),
                             ("shrink", args.keep), ("regrow", args.total)]:
            start = time.monotonic()
            if phase == "warm":
                time.sleep(args.warm)
            else:
                cli("devices", str(total - 1), "--beamvm", "shared", "--reception", url,
                    "--timeout", wait, "--yes")
            changed = time.monotonic()
            report = cli("monitor", "--output", "graph", "--until", "settled",
                         "--expect", str(total), "--wait", wait)
            end = time.monotonic()
            after = reception_counts(counts)
            graph = report["graph"]["devices"]
            row = dict(mode="spares" if exchange else "control", phase=phase, expected=total,
                       reports=len(graph), settled=report["satisfied"], rounds=report["rounds"],
                       change_s=round(changed-start, 3), check_s=round(end-changed, 3),
                       elapsed_s=round(end-start, 3),
                       **{k: after[k]-before[k] for k in after})
            if len(graph) == total:
                row.update(traffic(graph, previous))
            if not row["settled"]:
                row["failed"] = [c["name"] for c in report["checks"] if not c["passed"]]
            print(json.dumps(row), flush=True)
            with output.open("a") as out:
                print(json.dumps(row), file=out)
            if not row["settled"]:
                return False
            before, previous = after, graph
        return True
    finally:
        try:
            # Stop the numbered Devices gracefully before killing the Monitor.
            subprocess.run([load["BEAMAUDIO"], "devices", "0", "--yes", "--timeout", wait],
                           env=env, capture_output=True, timeout=args.wait + 90)
            cleanup = subprocess.run([load["BEAMAUDIO"], "kill", "device", "--all", "--yes"],
                                     env=env, capture_output=True, text=True, timeout=180)
            if cleanup.returncode:
                raise RuntimeError(f"Cleanup failed: {cleanup.stderr[:300]}")
        finally:
            sntp.close()
            server.terminate()
            server.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--total", type=int, default=100)
    parser.add_argument("--keep", type=int, default=10)
    parser.add_argument("--warm", type=int, default=30)
    parser.add_argument("--wait", type=int, default=120)
    parser.add_argument("--only", choices=["control", "spares"], help="resume one arm of a comparison")
    parser.add_argument("--reverse", action="store_true")
    args = parser.parse_args()
    if not (5 <= args.keep < args.total <= 4096 and 1 <= args.wait <= 600 and args.warm >= 0):
        parser.error("require 5 <= keep < total <= 4096, positive wait up to 600 and nonnegative warm")
    folder = ROOT / "builds/test-artifacts"
    folder.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="neighbour-comparison-", dir=folder)) / "results.jsonl"
    print(output, flush=True)
    ok = True
    modes = (args.reverse, not args.reverse) if args.only is None else (args.only == "spares",)
    for exchange in modes:
        with tempfile.TemporaryDirectory(dir=ROOT / "builds/intermediates") as home:
            ok = trial(args, exchange, Path(home), output) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
