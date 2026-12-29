"""The Session load regression, run through beamaudio only. Regression level (regress-test).

A local Reception and time server, a fresh BA_CLI_HOME and this test's
settings (session-load.config: the broadcast is the synth's tone), then:

    beamaudio monitor --createsession                     an audio-less Monitor in a new Session
    beamaudio devices N --enable speaker                  N Devices join it
    beamaudio monitor --output graph --until joined       all in, each with a neighbour
    beamaudio monitor --output graph --watch              every Device reports to a Watch (swarm_watch)
    beamaudio control --devicename device-N --onair true  on air, streaming to a neighbour
    (play)
    beamaudio monitor --output graph --until playing      every listener playing; 4 neighbours
                                                          each, one direct group, clocks synced
    beamaudio control --devicename device-N --onair false
    beamaudio monitor --output graph --until silent       no streams left
    (--change-publisher: device-N-1 goes on air too, then device-N off air, each followed by the playing graph)
    beamaudio kill device --all --yes                           before the next run

Without audio (the shared VM default) the graph step is --until settled. Each
step's output is saved; shared background resource sampling runs throughout.
Devices and local services remain available afterwards; the next run cleans them.
"""
import argparse
import json
import os
import shutil
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE.parent / "Reception"))
sys.path.insert(0, str(HERE))
import local_reception
from local_sntp import SntpServer
from machine_load import Sampler
from console_output import result_label

BEAMAUDIO = str(ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio"))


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


def write_local_settings(path, sntp_port, loopback=False, spare_exchange=False):
    # Use the normal settings path; BA_TEST_SNTP_PORT is understood by the
    # integration probe, not the public CLI's Device launcher.
    settings = (HERE / "session-load.config").read_text()
    runtime = 'broadcast_capture_source => <<"synth">>'
    assert settings.count(runtime) == 1
    exchange = ",spare_exchange => true" if spare_exchange else ""
    path.write_text(settings.replace(runtime, runtime + exchange + (",direct_stun_urls => []" if loopback else "") +
                    f',clock_reference => {{ntp,"127.0.0.1",{sntp_port}}}'))


def step_object(out):
    try:
        decoded = json.loads(out)
        return decoded if isinstance(decoded, dict) else {}
    except ValueError:
        return {}


def audio_phase(step, graph, publisher, wait, play, change=None):
    """One Device on air; with change, a second joins it and the first then leaves,
    each transition followed by the playing check (every listener, new publisher included)."""
    def off(device):
        stopped = step(f"{device} off air", "control", "--devicename", device,
                       "--onair", "false", "--timeout", wait)
        if not stopped:
            # An unresponsive publisher cannot confirm stop; tear down
            # that Device and its children, retaining its diagnostic files.
            step(f"{device} kill after failed off air", "kill", "device",
                 "--devicename", device, "--timeout", wait)
        return stopped

    on_air = [publisher] + ([change] if change else [])
    stopped = True
    # Attempt off-air even when enabling/graph collection fails or raises.
    # Device homes and listeners remain available for diagnosis afterwards.
    try:
        ok = True
        for device in list(on_air):
            ok = step(f"{device} on air", "control", "--devicename", device,
                      "--onair", "true", "--timeout", wait)
            if ok:
                time.sleep(play)
                ok = graph("playing")
            if not ok:
                break
        if ok and change:
            on_air.remove(publisher)
            ok = off(publisher)
            if ok:
                time.sleep(play)  # the on-air flag reaches the report within about a second
                ok = graph("playing")
    finally:
        for device in on_air:
            stopped = off(device) and stopped
    silent = graph("silent")
    return ok and stopped and silent


def fixture_ports_free(ports):
    """A leftover ready file is removable only when both services have stopped."""
    for kind, port in ((socket.SOCK_STREAM, ports["reception_port"]),
                       (socket.SOCK_DGRAM, ports["sntp_port"])):
        with socket.socket(socket.AF_INET, kind) as sock:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            try:
                sock.bind(("127.0.0.1", port))
            except OSError:
                return False
    return True


def stop_previous_services(home):
    ready = home / "services.json"
    (home / "stop-services").touch()
    for _ in range(100):
        try:
            ports = json.loads(ready.read_text())
        except FileNotFoundError:
            return
        if fixture_ports_free(ports):
            ready.unlink(missing_ok=True)
            return
        time.sleep(.1)
    raise RuntimeError(f"Previous test services did not stop; retained {home}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--devices", type=int, default=1000, help="Devices besides the Monitor (default: 1000)")
    parser.add_argument("--wait", type=int, default=180, help="seconds each step may take (default: 180)")
    parser.add_argument("--play", type=float, default=5, help="seconds of tone before the playing graph (default: 5)")
    parser.add_argument("--beamvm", choices=["shared", "separate"],
                        help="shared by default for 16+ Devices unless audio is requested")
    parser.add_argument("--audio", action=argparse.BooleanOptionalAction, help="on-air steps (default: separate VMs up to 100 Devices)")
    parser.add_argument("--change-publisher", action="store_true",
                        help="a second Device goes on air, then the first goes off air; the playing check follows each change")
    parser.add_argument("--spare-exchange", action="store_true", help="experimental peer sampling during repair")
    parser.add_argument("--loopback-ice", action="store_true", help="use real UDP on loopback; bypass interface discovery and public STUN")
    parser.add_argument("--max-gossip-sent", type=int, help="cap total sent gossip envelopes across all Devices, since startup")
    parser.add_argument("--max-gossip-received", type=int, help="cap total received gossip envelopes across all Devices, since startup")
    parser.add_argument("--keep-running", action="store_true", help="leave the Devices and test services running for inspection")
    args = parser.parse_args()
    if any(n is not None and n < 0 for n in (args.max_gossip_sent, args.max_gossip_received)):
        parser.error("gossip caps must be non-negative")
    if args.beamvm is None:
        args.beamvm = "separate" if args.devices < 16 or args.audio or args.change_publisher else "shared"
    if args.beamvm == "shared" and args.audio:
        parser.error("--beamvm shared requires silent Devices")
    audio = args.devices <= 100 and args.beamvm == "separate" if args.audio is None else args.audio
    if args.change_publisher and not (audio and args.devices >= 3):
        parser.error("--change-publisher needs audio and at least 3 Devices")
    if not (2 <= args.devices <= 4096 and 1 <= args.wait <= 600):
        parser.error("use 2–4096 Devices and 1–600 seconds a step")
    if not (ROOT / "builds/intermediates/control/default/lib/ba_device/ebin/swarm_session.beam").is_file():
        parser.error("run ./build.sh core first (BEAM-Audio build missing)")
    if not (ROOT / "builds/Swarm/Reception/default/lib/reception/ebin/reception.app").is_file():
        parser.error("run ./build.sh core first (local Reception build missing)")
    (ROOT / "builds/test-artifacts").mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="session-load-", dir=ROOT / "builds/test-artifacts"))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = ROOT / "builds/intermediates" / ("session-load-shared" if args.beamvm == "shared" else "session-load-runtime")
    env = dict(os.environ, BA_CLI_HOME=str(home), BA_DEFAULT_SETTINGS=str(HERE / "session-load.config"))
    # Stop only this test's previous runtimes, before removing their state.
    if home.exists():
        subprocess.run([BEAMAUDIO, "kill", "device", "--all", "--yes"], env=env, capture_output=True, check=True)
        stop_previous_services(home)
        # An empty shared VM removes its record as it exits, within a few seconds.
        for _ in range(100):
            if not (home / "shared-vm.json").exists():
                break
            time.sleep(.1)
        shutil.rmtree(home)
    home.mkdir(parents=True, mode=0o700)
    with (home / "services.log").open("w") as log:
        services = subprocess.Popen([sys.executable, str(Path(__file__).resolve()),
                                     "--serve-fixtures", str(home), str(port)], stdout=log, stderr=log)
    for _ in range(150):
        if (home / "services.json").exists():
            break
        if services.poll() is not None:
            raise RuntimeError(f"Test services failed; see {home / 'services.log'}")
        time.sleep(.1)
    else:
        services.terminate()
        services.wait(timeout=5)
        raise TimeoutError("Test service startup")
    ports = json.loads((home / "services.json").read_text())
    url = f"ws://127.0.0.1:{port}/reception"
    settings = home / "session-load.config"
    write_local_settings(settings, ports["sntp_port"], args.loopback_ice, args.spare_exchange)
    env.update(BA_DEFAULT_SETTINGS=str(settings),
               **({"BA_TEST_LOOPBACK_ICE": "1", "BA_LOCAL_IP": "127.0.0.1"} if args.loopback_ice else {}))
    print(f"Runtime home (files retained for inspection): {home}", flush=True)
    with Sampler(home=str(home), log=output / "resources.log") as resources:
        steps = iter(range(1, 100))

        def step(name, *command):
            started = time.monotonic()
            resources.write(f"step begin: {name}")
            try:
                done = subprocess.run([BEAMAUDIO, *command], env=env, capture_output=True, text=True, timeout=args.wait + 60)
                code, out, err = done.returncode, done.stdout, done.stderr
            except subprocess.TimeoutExpired:
                code, out, err = "timeout", "", f"no answer in {args.wait + 60}s"
            data = step_object(out)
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
                           "--beamvm", args.beamvm, *(["--enable", "speaker"] if audio else []), "--timeout", wait)
                  and graph("joined")
                  and step("watch graph", "monitor", "--output", "graph", "--watch", "--wait", wait))
            if ok and audio:
                ok = audio_phase(step, graph, publisher, wait, args.play,
                                 f"device-{args.devices - 1}" if args.change_publisher else None)
            elif ok:
                ok = graph("settled")
            print(f"Step outputs: {output}", flush=True)
            return 0 if ok else 1
        finally:
            # Snapshot logs into the result too; live runtime files stay put.
            # Copy logs only, never identities or saved settings.
            for log in Path(home).rglob("runtime.log*"):
                if log.is_file():
                    target = output / "runtime-logs" / log.relative_to(home)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(log, target)
            # Also on failure or Ctrl-C: hundreds of runtimes must not outlive the run.
            if args.keep_running:
                print(f"Devices still running; stop them with BA_CLI_HOME={home} beamaudio kill device --all --yes", flush=True)
            else:
                subprocess.run([BEAMAUDIO, "kill", "device", "--all", "--yes"], env=env, capture_output=True, timeout=600)
                stop_previous_services(home)


def serve_fixtures(home, port):
    """Keep loopback services alive with the retained Devices until the next run."""
    reception = local_reception.start_reception(port)
    sntp = SntpServer()
    ready = home / "services.json"
    ready.write_text(json.dumps({"sntp_port": sntp.port, "reception_port": port}))
    try:
        while not (home / "stop-services").exists():
            if reception.poll() is not None:
                raise RuntimeError("Local Reception stopped")
            time.sleep(.2)
    finally:
        sntp.close()
        reception.terminate()
        try:
            reception.wait(timeout=5)
        except subprocess.TimeoutExpired:
            reception.kill()
            reception.wait()
        ready.unlink(missing_ok=True)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--serve-fixtures":
        serve_fixtures(Path(sys.argv[2]), int(sys.argv[3]))
    else:
        sys.exit(main())
