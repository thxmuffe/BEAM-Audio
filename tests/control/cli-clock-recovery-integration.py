#!/usr/bin/env python3
"""A sender whose engine clock is hours off Session time recovers by itself.

Two real CLI Devices: a sender (the synth's tone as broadcast) and a listener. Once audio plays,
the sender engine's clock map is moved 6 h 48 min into the past, as a host clock
that stopped during sleep leaves it. Every packet is then stamped hours old. At
its next UTC reading the sender must notice, re-anchor, and the listener must
play again without anyone restarting an app. No audio hardware, no OS clock change.

Then the listener, which plays but captures nothing, loses 140 s the same way
(a Mac that slept with its microphone off). It must step back too, not slew for days.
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

CLI = ROOT / "scripts/cli/beamaudio"
SHIFT_MS = -24484000  # what the iPhone measurement showed: 6 h 48 min
RESPONSE_MS = 200
SLEEP_MS = -140000  # what a Mac's 140 s sleep left Mac Web's engine (2026-12-20)


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-clock-recovery-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(
        "{runtime,#{broadcast_capture_source => <<\"synth\">>,audio_output => null,"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_ENGINE_TEST_HOOKS="1")
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def stream():
        rows = call("listener", "audio_streams")["speakers"]
        assert len(rows) == 1, rows
        return rows[0]

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "sender", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "sender", scalar=True)
        run("new", "device", "--devicename", "listener", "--joinsession", invitation,
            "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "sender,listener", "--until", "ready", "--timeout", "60s")
        run("control", "--devicename", "sender", "--onair", "true", "--timeout", "60s")
        run("wait", "device", "--devicename", "listener", "--until", "audio-flowing", "--timeout", "60s")
        # A fixed Response time: an Automatic one reacting to the shifted
        # readings is a different question from re-anchoring the clock.
        call("sender", "offset", offset_ms=RESPONSE_MS)
        deadline = time.monotonic() + 30
        while stream()["delay_ms"] != RESPONSE_MS:
            assert time.monotonic() < deadline, ("the listener never took the fixed Response time", stream())
            time.sleep(.2)
        time.sleep(2)
        before = stream()
        assert before["packets"] > 0 and before["late"] == 0, before

        call("sender", "test_clock_shift", ms=SHIFT_MS)

        # The sender notices at its next reading and re-anchors; the listener plays again.
        deadline = time.monotonic() + 30
        while True:
            time.sleep(1)
            now = stream()
            if now["packets"] > before["packets"] + 100:
                break
            assert time.monotonic() < deadline, ("the listener never played again after the clock shift", before, now)
        settled = stream()
        time.sleep(3)
        after = stream()
        assert after["packets"] > settled["packets"] + 100, ("audio stopped again", settled, after)
        assert after["late"] - settled["late"] <= 5, ("packets keep arriving late", settled, after)
        log = (home / "devices" / "sender" / "runtime.log").read_text(errors="replace")
        assert "Audio clock stepped by" in log, "the sender did not report re-anchoring its clock"

        listener_log = home / "devices" / "listener" / "runtime.log"
        assert "Audio clock stepped by" not in listener_log.read_text(errors="replace")
        call("listener", "test_clock_shift", ms=SLEEP_MS)
        deadline = time.monotonic() + 30
        while "Audio clock stepped by" not in listener_log.read_text(errors="replace"):
            assert time.monotonic() < deadline, "a Device that captures nothing never re-anchored a 140 s clock gap"
            time.sleep(1)
        print("PASS: a sender clock 6 h 48 min off Session time was re-anchored at the next UTC reading; "
              f"the listener played again ({after['packets'] - before['packets']} packets since the shift); "
              "a listener that captures nothing re-anchored a 140 s gap")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
