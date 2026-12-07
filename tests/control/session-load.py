"""The Session load regression, run through beamaudio only. Regression level (run-tests.py --all).

A local Reception and time server, a fresh BA_CLI_HOME and this test's
settings (session-load.config: the broadcast is the engine's own tone), then:

    beamaudio monitor --createsession                     an audio-less Monitor in a new Session
    beamaudio devices N --enable speaker                  N Devices join it
    beamaudio monitor --output graph --until joined       all in, each with a neighbour
    beamaudio control --devicename device-N --onair true  on air, streaming to a neighbour
    (play)
    beamaudio monitor --output graph --until playing      every listener playing; 4 neighbours
                                                          each, one direct group, clocks synced
    beamaudio control --devicename device-N --onair false
    beamaudio monitor --output graph --until silent       no streams left
    beamaudio kill device --all                           teardown, answering or not

Without audio (above 100 Devices) the graph step is --until settled. Each
step's output is saved; shared background resource sampling runs throughout.
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
sys.path.insert(0, str(HERE))
import local_reception
from local_sntp import SntpServer
from machine_load import Sampler
from console_output import result_label

BEAMAUDIO = str(ROOT / "scripts/cli/beamaudio")


def gossip_checks(graph, expected, max_sent=None, max_received=None):
    """Optional cumulative caps: missing counter reports never mean zero work."""
    stats = graph.get("stats", {})
    reported = stats.get("gossip_reporting_devices", 0)
    checks = []
    for key, limit in (("sent", max_sent), ("received", max_received)):
        if limit is None:
            continue
        total = stats.get("gossip_" + key)
        checks.append({"name": f"Gossip {key} <= {limit}",
                       "passed": reported == expected and isinstance(total, int) and total <= limit,
                       "details": [f"{total} {key}; {reported}/{expected} counter reports"]})
    return checks


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--devices", type=int, default=1000, help="Devices besides the Monitor (default: 1000)")
    parser.add_argument("--wait", type=int, default=180, help="seconds each step may take (default: 180)")
    parser.add_argument("--play", type=float, default=5, help="seconds of tone before the playing graph (default: 5)")
    parser.add_argument("--audio", action=argparse.BooleanOptionalAction, help="on-air steps (default: up to 100 Devices)")
    parser.add_argument("--loopback-ice", action="store_true", help="use real UDP on loopback; bypass interface discovery and public STUN")
    parser.add_argument("--max-gossip-sent", type=int, help="cap total sent gossip envelopes across all Devices, since startup")
    parser.add_argument("--max-gossip-received", type=int, help="cap total received gossip envelopes across all Devices, since startup")
    args = parser.parse_args()
    if any(n is not None and n < 0 for n in (args.max_gossip_sent, args.max_gossip_received)):
        parser.error("gossip caps must be non-negative")
    audio = args.devices <= 100 if args.audio is None else args.audio
    if not (2 <= args.devices <= 4096 and 1 <= args.wait <= 600):
        parser.error("use 2–4096 Devices and 1–600 seconds a step")
    if not (ROOT / "builds/intermediates/control/default/lib/ba_device/ebin/ba_session.beam").is_file():
        parser.error("compile BEAM-Audio first (rebar3 compile)")
    (ROOT / "builds/test-artifacts").mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="session-load-", dir=ROOT / "builds/test-artifacts"))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    with tempfile.TemporaryDirectory(prefix="ba-session-load-") as home, \
            Sampler(home=home, log=output / "resources.log") as resources:
        url = f"ws://127.0.0.1:{port}/reception"
        reception = local_reception.start_reception(port)
        sntp = SntpServer()
        env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS=str(HERE / "session-load.config"),
                   BA_TEST_SNTP_PORT=str(sntp.port), **({"BA_TEST_LOOPBACK_ICE": "1"} if args.loopback_ice else {}))
        steps = iter(range(1, 100))

        def step(name, *command):
            started = time.monotonic()
            resources.write(f"step begin: {name}")
            try:
                done = subprocess.run([BEAMAUDIO, *command], env=env, capture_output=True, text=True, timeout=args.wait + 60)
                code, out, err = done.returncode, done.stdout, done.stderr
            except subprocess.TimeoutExpired:
                code, out, err = "timeout", "", f"no answer in {args.wait + 60}s"
            try:
                data = json.loads(out)
            except ValueError:
                data = {}
            checks = data.get("checks", [])
            if "graph" in data:
                extra = gossip_checks(data["graph"], args.devices + 1, args.max_gossip_sent, args.max_gossip_received)
                checks = checks + extra
                data["checks"] = checks
                if any(not c["passed"] for c in extra):
                    code = 1
                    data["satisfied"] = False
                out = json.dumps(data)
                counts = data["graph"].get("stats", {})
                print(f"Gossip: sent {counts.get('gossip_sent', 'unknown')} · received {counts.get('gossip_received', 'unknown')}"
                      f" · reports {counts.get('gossip_reporting_devices', 0)}/{args.devices + 1}", flush=True)
            (output / f"{next(steps):02}-{name}.json").write_text(out + err)
            resources.write(f"step end: {name}, exit {code}, {time.monotonic() - started:.1f}s")
            print(f"{result_label(code == 0)}: {name} ({time.monotonic() - started:.1f}s)", flush=True)
            for check in checks:
                print(f"  {result_label(check['passed'])}: {check['name']}", flush=True)
                for line in [] if check["passed"] else check["details"][:20]:
                    print(f"    {line}", flush=True)
            if code and not checks:
                print(f"  {err.strip()[:600]}", flush=True)
            return code == 0

        wait, publisher, expect = f"{args.wait}s", f"device-{args.devices}", str(args.devices + 1)
        graph = lambda until: step(f"graph {until}", "monitor", "--output", "graph", "--until", until,
                                   "--expect", expect, "--wait", wait)
        try:
            ok = (step("Monitor creates the Session", "monitor", "--createsession", "--reception", url, "--timeout", wait)
                  and step(f"{args.devices} Devices join", "devices", str(args.devices), "--reception", url,
                           *(["--enable", "speaker"] if audio else []), "--timeout", wait)
                  and graph("joined"))
            if ok and audio:
                ok = step(f"{publisher} on air", "control", "--devicename", publisher, "--onair", "true", "--timeout", wait)
                if ok:
                    time.sleep(args.play)
                    ok = graph("playing")
                ok = step(f"{publisher} off air", "control", "--devicename", publisher, "--onair", "false",
                          "--timeout", wait) and ok and graph("silent")
            elif ok:
                ok = graph("settled")
            print(f"Step outputs: {output}", flush=True)
            return 0 if ok else 1
        finally:
            subprocess.run([BEAMAUDIO, "kill", "device", "--all"], env=env, capture_output=True)
            sntp.close()
            reception.terminate()
            try:
                reception.wait(timeout=5)
            except subprocess.TimeoutExpired:
                reception.kill()
                reception.wait()


if __name__ == "__main__":
    sys.exit(main())
