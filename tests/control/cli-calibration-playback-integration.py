#!/usr/bin/env python3
"""A Device without a calibration controller plays in a neighbour's round and nothing more.

Two CLI Devices share the simulated room of cli-session-calibration-integration.py.
The second runs with calibration_controller set to none. The first one's
/calibrate hears both of its outputs; the second records nothing, sends an
empty result, keeps its delay and cannot start a round itself.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("rounds", HERE / "cli-session-calibration-integration.py")
rounds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rounds)


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-calibration-playback-"))
    sntp = reception = None
    env = dict(os.environ, HOME=str(home), BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(home / "master.config"),
               BA_AUDIO_ENGINE=str(home / "room_engine"), BA_TEST_ROOM=str(home / "room"))
    env.pop("BA_EXTENSIONS", None)
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False, **extra):
        done = subprocess.run([str(rounds.CLI), *command], cwd=rounds.ROOT, capture_output=True, text=True, timeout=90,
                              env=dict(env, **extra))
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def chat(name):
        return [str(m.get("text")) for m in call(name, "snapshot").get("messages", [])]

    try:
        rounds.build_room_engine(home / "room_engine")
        sntp = rounds.SntpServer()
        reception = rounds.local_reception.start_reception(port)
        (home / "master.config").write_text(f"{{runtime,#{{clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "full", "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s", BA_TEST_ROOM_SEAT="0")
        invitation = run("get", "invitation", "--devicename", "full", scalar=True)
        run("new", "device", "--devicename", "plain", "--joinsession", invitation, "--reception", url,
            "--enable", "speaker", "--timeout", "60s", BA_TEST_ROOM_SEAT="1",
            ERL_FLAGS="-ba_device calibration_controller none")
        run("wait", "device", "--devicename", "full,plain", "--until", "ready", "--timeout", "60s")
        time.sleep(5)  # the neighbour path settles
        for name in ("full", "plain"):
            call(name, "policy", key="calibration", value="always")
        plain = call("plain", "snapshot")["device"]
        before = call("plain", "calibration_results")
        assert before["session"] is None, before

        result = run("calibrate", "all", "full")
        heard = [p for p in result["pairs"] if p["output_device"] == plain]
        assert sorted(p["output_channel"] for p in heard) == [1, 2] and all(p["detected"] for p in heard), result["pairs"]
        assert all(abs(p["arrival_ms"] - rounds.SIMULATED_MS - rounds.APART_MS) < 1 for p in heard), heard
        deadline = time.monotonic() + 20
        while not any("finished speaker-only calibration" in t for t in chat("plain")):
            assert time.monotonic() < deadline, chat("plain")
            time.sleep(1)
        assert any("playing calibration sweeps without recording" in t for t in chat("plain")), chat("plain")
        peers = {q["device"]: q["pairs"] for q in call("full", "calibration_results")["session"]["peers"]}
        assert peers == {plain: []}, peers
        after = call("plain", "calibration_results")
        assert (after["session"], after["applied"]) == (None, before["applied"]), (before, after)
        print("PASS: the plain Device's outputs were measured; it recorded nothing and kept its delay", flush=True)

        refused = subprocess.run([str(rounds.CLI), "call", "device", "--devicename", "plain", "--request",
                                  json.dumps(dict(method="send", text="/calibrate"))],
                                 cwd=rounds.ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert refused.returncode and "cannot start or configure a round" in refused.stderr, refused
        assert call("full", "calibration_results")["session"]["round"] == result["round"]
        print("PASS: the plain Device cannot start a round")
    finally:
        subprocess.run([str(rounds.CLI), "kill", "device", "--all", "--yes"], cwd=rounds.ROOT, env=env, capture_output=True, timeout=60)
        if reception:
            reception.terminate()
        if hasattr(sntp, "close"):
            sntp.close()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
