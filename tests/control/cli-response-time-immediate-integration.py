#!/usr/bin/env python3
"""A changed Response time is heard at once, by everyone.

Real CLI Devices: one on air (the synth), two listeners with null output. A
fixed value must reach both listeners' speakers, and a step of automatic must
be calculated from the delays already measured, each within a second. The
times include starting the CLI, measured on its own and subtracted.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
import local_reception
from local_sntp import SntpServer

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-response-now-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(
        "{runtime,#{broadcast_capture_source => <<\"synth\">>,audio_output => null,"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings))
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(target, method, **kwargs):
        reply = run("call", "device", "--devicename", target, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def wait(what, seconds, read, done):
        deadline = time.monotonic() + seconds
        while not done(value := read()):
            assert time.monotonic() < deadline, (what, value)
            time.sleep(.5)
        return value

    def delays():
        found = {}
        def read(name):
            found[name] = [r["delay_ms"] for r in call(name, "audio_streams")["speakers"]]
        threads = [threading.Thread(target=read, args=(n,)) for n in ("l1", "l2")]
        [t.start() for t in threads], [t.join() for t in threads]
        return found["l1"] + found["l2"]

    def change(value, done, limit=20):
        """Seconds until both listeners play at it, less one CLI call each way."""
        call("s1", "offset", offset_ms=value, ack_only=True)
        sent = time.monotonic()
        while not done(now := delays()):
            assert time.monotonic() - sent < limit, (value, now)
        return max(0, time.monotonic() - sent - cost), now

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "s1", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "s1", scalar=True)
        for name in ("l1", "l2"):
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "s1,l1,l2", "--until", "ready", "--timeout", "60s")
        run("control", "--devicename", "s1", "--onair", "true", "--timeout", "60s")
        call("s1", "offset", offset_ms=700)
        wait("no playback", 40, delays, lambda d: d == [700, 700])
        time.sleep(8)  # they have measured their delays
        started = time.monotonic()
        delays()
        cost = time.monotonic() - started
        slow = []
        for value in (300, 900, 400):
            seconds, _ = change(value, lambda d: d == [value, value])
            print(f"fixed {value} ms: both listeners after {seconds:.2f} s", flush=True)
            slow += [seconds] if seconds > 1 else []
        before = 400
        for mode in ("automatic+1", "automatic+2", "automatic+1", "automatic-1", "automatic-2"):
            seconds, now = change(mode, lambda d: d[0] == d[1] != before)
            print(f"{mode}: {before} -> {now[0]} ms after {seconds:.2f} s", flush=True)
            before = now[0]
            slow += [seconds] if seconds > 1 else []
        assert not slow, f"changes took up to {max(slow):.1f} s"
        print("PASS: a fixed value and every step of automatic reach all listeners within a second", flush=True)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
