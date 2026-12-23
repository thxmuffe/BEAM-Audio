#!/usr/bin/env python3
"""Check grant and on_air rights across a change of broadcaster."""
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


def main(check=None, sender_env=None):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-response-rights-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(
        "{runtime,#{broadcast_capture_source => <<\"synth\">>,audio_output => null,"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings))
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False, extra=None):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env={**env, **(extra or {})}, capture_output=True, text=True, timeout=90)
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

    def policy(name):
        return call(name, "snapshot")["clock"]["offset_policy"]

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "creator", "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s", extra=sender_env)
        invitation = run("get", "invitation", "--devicename", "creator", scalar=True)
        for name, enable in (("mac", "broadcast,speaker"), ("phone", "speaker")):
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", enable, "--timeout", "60s", extra=sender_env if name == "mac" else None)
        run("wait", "device", "--devicename", "creator,mac,phone", "--until", "ready", "--timeout", "60s")
        call("creator", "grant_privilege", device=call("mac", "snapshot")["device"], privilege="on_air")
        rights = wait("on_air never arrived", 20, lambda: call("mac", "snapshot")["session"]["privileges"],
                      lambda held: "on_air" in held)
        assert "grant" not in rights, rights
        run("control", "--devicename", "mac", "--onair", "true", "--timeout", "60s")
        if check:
            return check(run, call, wait, policy)
        call("creator", "offset", offset_ms=350)
        wait("grant setting not received", 5, lambda: policy("mac"),
             lambda p: not p["automatic"] and p["offset_ms"] == 350)
        run("kill", "device", "--devicename", "creator", "--yes")
        call("mac", "offset", offset_ms=500)
        wait("on_air setting not received", 5, lambda: policy("phone"),
             lambda p: not p["automatic"] and p["offset_ms"] == 500)
        print("PASS: on_air can change the manual setting after the grant holder leaves")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
