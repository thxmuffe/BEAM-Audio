#!/usr/bin/env python3
"""A Device's output stays open while its speaker is on in a live Session.

Two real CLI Devices with a null output, and nobody on air. The listener's speaker
is on: its engine must open the output and keep it running, silent, so that an
iPhone app in the background or an attached Bluetooth speaker does not go to
sleep. The sender's speaker is off: its output stays closed. Muting the
listener closes its output; unmuting opens it again.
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

CLI = ROOT / "scripts/cli/beamaudio"


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-output-keep-"))
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text("{runtime,#{audio_output => null}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings))
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def output(name):
        try:
            stats = call(name, "audio_streams")
        except AssertionError:
            return 0, False  # no engine running: no output
        return stats.get("output_rate", 0), stats.get("output_kept", False)

    def wait(name, want, what):
        deadline = time.monotonic() + 20
        while True:
            rate, kept = output(name)
            if (rate > 0 and kept) == want:
                return rate
            assert time.monotonic() < deadline, (what, name, rate, kept)
            time.sleep(0.5)

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "sender", "--createsession", "--reception", url, "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "sender", scalar=True)
        run("new", "device", "--devicename", "listener", "--joinsession", invitation,
            "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "sender,listener", "--until", "ready", "--timeout", "60s")

        rate = wait("listener", True, "the listener's speaker is on but its output is not kept open")
        assert output("sender")[0] == 0, ("the sender's speaker is off but its output is open", output("sender"))
        time.sleep(3)
        assert output("listener")[0] > 0, "the kept output closed by itself"

        call("listener", "speaker_mute", muted=True)
        wait("listener", False, "muting the speaker did not close the kept output")
        call("listener", "speaker_mute", muted=False)
        wait("listener", True, "unmuting the speaker did not open the output again")
        print(f"PASS: with its speaker on and nobody on air, the listener kept its output open ({rate} Hz); "
              "the sender's stayed closed; muting closed it and unmuting opened it again")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
