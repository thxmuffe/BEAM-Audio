"""One real Session run through the beamaudio CLI and checked from its graph.

A local Reception and time server; a Monitor Device that creates the Session
and plays nothing; `beamaudio devices N` joins N more, speakers on; then
`beamaudio monitor --output graph` collects every Device's published state
(gossip, merged at the Monitor) until every Device is in with a neighbour.
Then the last Device goes on air with the engine's tone (session-graph.config)
and the graphs must show an open audio path to every listener, each one
playing it, all Devices in one group over direct links and every clock
synchronized; after off air, no streams. `beamaudio kill device --all` ends it. Every
Device lives under a fresh BA_CLI_HOME, so each run is a new Session.

    python3 tests/control/session_graph.py --devices 16
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import secrets
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
sys.path.insert(0, str(HERE))
BEAMAUDIO = ROOT / "scripts/cli/beamaudio"
SETTINGS = HERE / "session-graph.config"
NEIGHBOUR_TARGET = 4  # ba_neighbours: a Device searches until it has this many, then stops.


def direct_component(graph, start):
    """The Devices reachable from start over direct (UDP) neighbour links."""
    links = {}
    for edge in graph["neighbour_graph"]["edges"]:
        if edge["route"] == "direct":
            links.setdefault(edge["a"], set()).add(edge["b"])
            links.setdefault(edge["b"], set()).add(edge["a"])
    seen, frontier = {start}, [start]
    for node in frontier:
        for other in links.get(node, ()):
            if other not in seen:
                seen.add(other)
                frontier.append(other)
    return seen


def check_graph(graph, expected):
    """[(check, passed, details)] for one collected Session graph of expected Devices."""
    names, devices = graph.get("names", {}), graph.get("devices", {})
    label = lambda device: names.get(device, device[:12])
    missing = graph.get("coverage", {}).get("missing", [])
    lonely = sorted(label(d) for d, report in devices.items() if not report.get("neighbours"))
    target = min(NEIGHBOUR_TARGET, expected - 1)
    short = sorted(f"{label(d)}: {len(report.get('neighbours', []))}" for d, report in devices.items()
                   if len(report.get("neighbours", [])) < target)
    reached = direct_component(graph, min(devices)) if devices else set()
    unreached = sorted(label(d) for d in devices if d not in reached)

    def clock_problem(report):
        clock = report.get("clock")
        if clock is None:
            return "no clock in its report"
        if not clock["synchronized"] or clock["ntp_readings"] < 1:
            return f"not synchronized ({clock['ntp_readings']} time-server readings)"
        return f"last time-server read failed: {clock['error']}" if "error" in clock else None
    clocks = sorted(f"{label(d)}: {problem}" for d, report in devices.items() if (problem := clock_problem(report)))
    return [
        ("Devices in the Session", len(names) == expected, [f"{len(names)}/{expected} present"]),
        ("Devices reported to the Monitor", len(devices) == expected and not missing,
         [f"{len(devices)}/{expected} reported"] + [f"no report from {label(d)}" for d in missing]),
        ("Devices with neighbours", not lonely and len(devices) == expected, [f"no neighbours: {d}" for d in lonely]),
        (f"Neighbour search converged ({target} each)", not short and len(devices) == expected,
         [f"below {target} neighbours: {d}" for d in short]),
        ("Devices reachable over UDP", len(reached) == expected,
         [f"{len(reached)}/{expected} in one direct-link group"] + [f"not reached: {d}" for d in unreached]),
        ("Clocks synchronized", not clocks and len(devices) == expected, clocks),
    ]


def check_joined(graph, expected):
    """Enough to start playback: every Device in the Session, reported, with a neighbour."""
    return check_graph(graph, expected)[:3]


def check_streams_closed(graph):
    """Before on air and after off air: no audio streams anywhere."""
    edges = graph["stream_graph"]["edges"]
    return [("No audio streams", not edges, [f"{len(edges)} stream links, {graph['stats']['open_streams']} open"])]


def check_on_air(graph, publisher, listeners, loss=0):
    """While the publisher is on air: an open path to every listener, and each
    listener (from its own published counters) playing the tone."""
    from session_load_audio import graph_audio
    names, devices = graph.get("names", {}), graph.get("devices", {})
    label = lambda device: names.get(device, device[:12])
    active = [(e["provider"], e["listener"]) for e in graph["stream_graph"]["edges"] if e["open"] and not e["held"]]
    reached, frontier = {publisher}, [publisher]
    for node in frontier:
        for provider, listener in active:
            if provider == node and listener not in reached:
                reached.add(listener)
                frontier.append(listener)
    unreached = sorted(label(d) for d in listeners if d not in reached)
    playing = []
    for device in [publisher, *listeners]:
        failures = []
        graph_audio(devices.get(device, {}), device == publisher, failures, loss)
        playing.extend(f"{label(device)}: {failure}" for failure in failures)
    startup = [label(d) for d in listeners
               if not devices.get(d, {}).get("audio_measurements", {}).get("speaker_start_ms")]
    return [
        ("Open audio path to every listener", not unreached,
         [f"{len(listeners) - len(unreached)}/{len(listeners)} listeners reached"] + [f"not reached: {d}" for d in unreached]),
        ("Publisher sending, listeners playing", not playing, playing),
        ("Speaker startup measured", not startup, [f"no measurement: {d}" for d in startup]),
    ]


class Cli:
    """beamaudio, with this run's own home and settings in its environment."""
    def __init__(self, env):
        self.env = env

    def __call__(self, *args, timeout=600):
        done = subprocess.run([str(BEAMAUDIO), *args], env=self.env, capture_output=True, text=True, timeout=timeout)
        if done.returncode:
            raise RuntimeError(f"beamaudio {' '.join(args[:2])} failed ({done.returncode}): "
                               f"{(done.stderr or done.stdout).strip()[:600]}")
        return json.loads(done.stdout)

    def api(self, name, method, **values):
        """A Device API call on the local Device called name."""
        reply = self("call", "device", "--devicename", name, "--request", json.dumps({"method": method, **values}))
        return reply.get("result")

    def snapshot(self, name):
        return self("call", "device", "--devicename", name, "--request", '{"method":"snapshot"}')


def report(checks):
    from console_output import result_label
    for name, passed, details in checks:
        print(f"{result_label(passed)}: {name}", flush=True)
        if not passed:
            for line in details[:20]:
                print(f"  {line}", flush=True)
    return all(passed for _, passed, _ in checks)


def graph_until(cli, check, limit):
    """Collect graphs until check(graph) passes or limit seconds pass: (graph, checks, rounds, seconds)."""
    started, rounds = time.monotonic(), 0
    while True:
        graph = cli("monitor", "--output", "graph", "--devicename", "monitor")
        rounds += 1
        checks = check(graph)
        if all(passed for _, passed, _ in checks) or time.monotonic() - started > limit:
            return graph, checks, rounds, time.monotonic() - started
        time.sleep(1)


def broadcast(cli, publisher, enabled, limit):
    """Switch the publisher's broadcast and wait until its handler reports it done."""
    request_id = secrets.token_hex(16)
    cli.api(publisher, "audio_control", control="broadcast", enabled=enabled, request_id=request_id)
    end = time.monotonic() + limit
    while time.monotonic() < end:
        handler = cli.snapshot(publisher).get("handler", {})
        control = handler.get("audio_controls", {}).get("current", {}).get("broadcast", {})
        if control.get("request_id") == request_id:
            if control["state"] == "completed" and \
                    handler.get("audio", {}).get("broadcast", {}).get("state") == ("running" if enabled else "disabled"):
                return
            if control["state"] in ("failed", "superseded"):
                raise RuntimeError(f"broadcast {'on' if enabled else 'off'} did not complete: {control}")
        time.sleep(.2)
    raise RuntimeError(f"broadcast {'on' if enabled else 'off'} not done within {limit:g}s")


def on_air(cli, args, expected, joined, output):
    """The last Device goes on air; the graphs must show every listener playing
    and, by then, the whole Session settled (direct links, clocks)."""
    publisher = f"device-{args.devices}"
    ids = {name: cli.snapshot(name)["device"] for name in ("monitor", publisher)}
    listeners = [d for d in joined["devices"] if d not in ids.values()]
    # The Monitor created the Session, so it may let another Device on air.
    cli.api("monitor", "grant_privilege", device=ids[publisher], privilege="on_air")
    end = time.monotonic() + args.audio_seconds
    while "on_air" not in cli.snapshot(publisher)["session"].get("privileges", []):
        if time.monotonic() > end:
            raise RuntimeError(f"{publisher} did not receive the on-air privilege within {args.audio_seconds:g}s")
        time.sleep(.2)
    broadcast(cli, publisher, True, args.audio_seconds)
    print(f"{publisher} on air with the engine's tone", flush=True)
    try:
        graph, checks, rounds, seconds = graph_until(
            cli, lambda g: check_on_air(g, ids[publisher], listeners, args.loss) + check_graph(g, expected)[3:],
            args.phase_timeout)
        (output / "graph-on-air.json").write_text(json.dumps(graph, indent=1))
        ok = report(checks)
        print(f"  on air: {rounds} graph rounds, {seconds:.1f}s", flush=True)
    finally:
        broadcast(cli, publisher, False, args.audio_seconds)
    graph, checks, _, seconds = graph_until(cli, check_streams_closed, args.audio_seconds)
    (output / "graph-off-air.json").write_text(json.dumps(graph, indent=1))
    print(f"Off air ({seconds:.1f}s)", flush=True)
    return report(checks) and ok


def exercise(cli, args, url, output):
    from console_output import result_label
    born = time.monotonic()
    # The Monitor plays nothing (no capability enabled); the others have speakers on.
    cli("new", "device", "--devicename", "monitor", "--createsession", "--reception", url, "--enable", "",
        "--timeout", "60s")
    joined = cli("devices", str(args.devices), "--devicename", "monitor", "--reception", url, "--enable", "speaker",
                 "--timeout", f"{int(args.phase_timeout)}s", timeout=args.phase_timeout + 60)
    join_s = time.monotonic() - born
    expected = args.devices + 1
    print(f"{result_label(len(joined['started']) == args.devices)}: Devices joined {len(joined['started']) + 1}/{expected} "
          f"in {join_s:.1f}s", flush=True)

    # Playback may start once every Device is in and has a neighbour; the rest
    # of the Session (direct links, clocks) is checked on the on-air graphs.
    # Without audio, every Session check here.
    check = check_joined if args.audio_seconds else check_graph
    graph, checks, rounds, settled_s = graph_until(
        cli, lambda g: check(g, expected) + check_streams_closed(g), args.phase_timeout)
    (output / "graph.json").write_text(json.dumps(graph, indent=1))
    ok = report(checks)
    print(json.dumps({"devices": expected, "join_s": round(join_s, 1), "graph_rounds": rounds,
                      "settled_s": round(settled_s, 1) if ok else None, "stats": graph.get("stats"),
                      "graph": str(output / "graph.json")}), flush=True)
    if ok and args.audio_seconds:
        ok = on_air(cli, args, expected, graph, output)
    return 0 if ok else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--devices", type=int, default=16, help="Devices besides the Monitor (default: 16)")
    parser.add_argument("--phase-timeout", type=float, default=180, help="seconds to join, and then for each phase of graph checks (default: 180)")
    parser.add_argument("--loopback-ice", action="store_true", help="use real UDP on loopback; bypass interface discovery and public STUN")
    parser.add_argument("--audio-seconds", type=float, default=30, help="limit for the on-air grant and each broadcast switch, and for streams to close; 0 skips audio (default: 30)")
    parser.add_argument("--loss", type=int, default=0, help="percent of audio packets the publisher drops, to exercise recovery (default: 0)")
    parser.add_argument("--output", type=Path, help="new directory for the final graph (default: under builds/test-artifacts)")
    args = parser.parse_args()
    if not (2 <= args.devices <= 1000 and args.audio_seconds >= 0 and 0 <= args.loss <= 50):
        parser.error("use 2–1000 Devices and 0–50% loss")
    if not any(ROOT.glob("builds/intermediates/control/default/lib/ba_device/ebin/ba_session.beam")):
        parser.error("compile BEAM-Audio first (rebar3 compile)")
    if args.output is None:
        (ROOT / "builds/test-artifacts").mkdir(parents=True, exist_ok=True)
        args.output = Path(tempfile.mkdtemp(prefix="session-graph-", dir=ROOT / "builds/test-artifacts"))
    else:
        args.output.mkdir(parents=True)
    import local_reception
    from local_sntp import SntpServer
    with tempfile.TemporaryDirectory(prefix="ba-session-graph-") as home:
        # A fresh home: new identities and a new Session every run, and this
        # test's own master settings.
        env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS=str(SETTINGS))
        if args.loopback_ice:
            env["BA_TEST_LOOPBACK_ICE"] = "1"
        if args.loss:
            env["BA_TEST_LOSS"] = str(args.loss)
        cli = Cli(env)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        reception = local_reception.start_reception(port)
        sntp = SntpServer()
        env["BA_TEST_SNTP_PORT"] = str(sntp.port)
        try:
            return exercise(cli, args, f"ws://127.0.0.1:{port}/reception", args.output)
        except (RuntimeError, OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
            print(f"Session graph test incomplete: {exc}", file=sys.stderr)
            return 1
        finally:
            # Nothing may outlive the test, answering or not.
            subprocess.run([str(BEAMAUDIO), "kill", "device", "--all"], env=env, capture_output=True)
            sntp.close()
            reception.terminate()
            try:
                reception.wait(timeout=5)
            except subprocess.TimeoutExpired:
                reception.kill()
                reception.wait()


if __name__ == "__main__":
    sys.exit(main())
