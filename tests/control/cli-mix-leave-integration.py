#!/usr/bin/env python3
"""When one of two Devices on air is gone, the other returns to full level.

Real CLI Devices: two senders on air with the synth and a listener with null
output. Two streams get 1/sqrt(2) each (-3 dB). One sender quits; the
listener's mix must be back at 0 dB within 3 s, long before the lost stream
itself is given up. Then the others leave, each within 2 s.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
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
    home = Path(tempfile.mkdtemp(prefix="ba-mix-leave-"))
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

    def mix():
        streams = call("listener", "audio_streams")
        return streams["mix_gain_cdb"], len(streams["speakers"])

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "s1", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "s1", scalar=True)
        for name, enable in (("s2", "broadcast"), ("listener", "speaker")):
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", enable, "--timeout", "60s")
        run("wait", "device", "--devicename", "s1,s2,listener", "--until", "ready", "--timeout", "60s")
        call("s1", "offset", offset_ms=200)
        call("s1", "grant_privilege", device=call("s2", "snapshot")["device"], privilege="on_air")
        wait("no on_air right", 20, lambda: call("s2", "snapshot")["session"]["privileges"], lambda held: "on_air" in held)
        for name in ("s1", "s2"):
            run("control", "--devicename", name, "--onair", "true", "--timeout", "60s")
        wait("two streams never mixed", 40, mix, lambda m: abs(m[0] + 301) <= 5)
        run("kill", "device", "--devicename", "s2", "--yes")
        gone = time.monotonic()
        wait("the remaining stream stayed turned down", 30, mix, lambda m: m[0] == 0)
        seconds = time.monotonic() - gone
        print(f"back at full level after {seconds:.1f} s, with {mix()[1]} streams still open", flush=True)
        assert seconds <= 3, f"the remaining stream stayed turned down for {seconds:.1f} s"
        print("PASS: a Device that quits no longer turns the others down", flush=True)
        for name in ("listener", "s1"):  # playing, and on air
            started = time.monotonic()
            call(name, "leave_session")
            seconds = time.monotonic() - started
            assert seconds <= 2, f"{name} took {seconds:.1f} s to leave"
            print(f"{name} left in {seconds:.1f} s", flush=True)
        print("PASS: a Device leaves its Session at once", flush=True)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
