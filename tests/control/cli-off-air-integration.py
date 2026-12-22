#!/usr/bin/env python3
"""A Device off the air is shown off the air by the others.

Three real CLI Devices with null output. The creator takes the on-air right from the one on air: it stops
wanting to be on air and stays off when the right returns. Then it is killed on air and started again: the
others' old promise of its broadcast is taken back.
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
    home = Path(tempfile.mkdtemp(prefix="ba-off-air-"))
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

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def wait(what, seconds, read, done):
        deadline = time.monotonic() + seconds
        while not done(value := read()):
            assert time.monotonic() < deadline, (what, value)
            time.sleep(.5)
        return value

    def offers(name, device):
        return [o for o in call(name, "snapshot")["audio"]["offers"] if o["device"] == device]

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "creator", "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "creator", scalar=True)
        def join(name, enable):
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", enable, "--timeout", "60s")

        def on_air():
            run("control", "--devicename", "mac", "--onair", "true", "--timeout", "60s")
            for name in ("creator", "phone"):
                wait(f"{name} never saw the broadcast", 20, lambda: offers(name, mac), bool)

        def off_air(what, seconds=10):
            for name in ("creator", "phone"):
                wait(f"{what}: {name} still shows it on air", seconds, lambda: offers(name, mac), lambda o: not o)

        join("mac", "speaker")
        join("phone", "speaker")
        run("wait", "device", "--devicename", "creator,mac,phone", "--until", "ready", "--timeout", "60s")
        mac = call("mac", "snapshot")["device"]
        call("creator", "grant_privilege", device=mac, privilege="on_air")
        wait("on_air never arrived", 20, lambda: call("mac", "snapshot")["session"]["privileges"],
             lambda held: "on_air" in held)
        on_air()

        call("creator", "take_privilege", device=mac, privilege="on_air")
        off_air("right taken")
        wait("it still wants to be on air", 5, lambda: call("mac", "snapshot"),
             lambda s: not s["consent"]["broadcast"] and s["handler"]["audio"]["broadcast"]["state"] == "disabled")
        call("creator", "grant_privilege", device=mac, privilege="on_air")
        wait("on_air never returned", 20, lambda: call("mac", "snapshot")["session"]["privileges"],
             lambda held: "on_air" in held)
        time.sleep(3)
        off_air("right returned", 1)
        print("PASS: taking the on-air right takes the Device off air, and it stays off when the right returns", flush=True)

        on_air()
        run("kill", "device", "--devicename", "mac", "--yes")
        join("mac", "speaker")
        assert call("mac", "snapshot")["device"] == mac
        off_air("killed on air and started again", 20)
        print("PASS: a Device killed on air is shown off air once it is back", flush=True)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
