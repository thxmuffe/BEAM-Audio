#!/usr/bin/env python3
"""One volume for the whole Session: the last one set on air applies to every
stream and to calibration's sweeps, and calibration does not start below 5 %.

Four Devices with simulated sound cards (room_engine.cpp); d0 and d1 are on air,
and web plays on d0's output, like the Mac app and its Web UI."""
import importlib
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CLI = ROOT / "scripts/cli/beamaudio"
sys.path[:0] = [str(HERE), str(ROOT / "tests/Reception")]
import local_reception
from local_sntp import SntpServer

NAMES = ["d0", "d1", "d2", "web"]
SOUND = 8 * 48000 * 4  # bytes of sound in the room file; the knobs follow


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-session-volume-"))
    importlib.import_module("cli-session-calibration-integration").build_room_engine(home / "room_engine")
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(f"{{runtime,#{{clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, HOME=str(home), BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_AUDIO_ENGINE=str(home / "room_engine"), BA_TEST_ROOM=str(home / "room"))
    env.pop("BA_EXTENSIONS", None)
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False, seat=0):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, capture_output=True, text=True, timeout=90,
                              env=dict(env, BA_TEST_ROOM_SEAT=str(seat), **({"BA_TEST_ROOM_OUTPUT": "0"} if seat == 3 else {})))
        assert done.returncode == 0, (command[:3], done.stderr[-800:], done.stdout[-300:])
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(who, method, **kwargs):
        reply = run("call", "device", "--devicename", who, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def turn(name, volume):
        with open(home / "room", "r+b") as room:
            for seat in [0, 3] if name == "d0" else [NAMES.index(name)]:
                room.seek(SOUND + 4 * seat)
                room.write(struct.pack("f", volume / 100))

    def until(what, check, timeout=30):
        deadline = time.monotonic() + timeout
        while not (value := check()):
            assert time.monotonic() < deadline, (what, {n: played(n) for n in NAMES}, [m["text"] for m in call("d0", "snapshot")["messages"]][-5:])
            time.sleep(1)
        return value

    def played(name):
        """The volume in percent at which name plays each stream now."""
        now = int(time.time() * 1000)
        latest = {r["details"]["ssrc"]: r["details"].get("volume_pct") for r in rows(name) if r["playback"]["to_ms"] > now - 4000}
        return sorted(latest.values(), key=str)

    def handover():
        """One Device leaves the air and another takes over. Nobody hears any other volume than their knob."""
        call("d0", "grant_privilege", device=ids["web"], privilege="on_air")
        until("web may go on air", lambda: "on_air" in call("web", "snapshot")["session"]["privileges"])
        run("control", "--devicename", "d0", "--onair", "true", "--timeout", "60s")
        until("both play d0", lambda: played("d2") == [60] and played("d1") == [60])
        time.sleep(6)  # from now on a change in the stream counts as a turned knob
        heard = []
        for before, after in (("d0", "web"), ("web", "d0"), ("d0", "web")):
            began = int(time.time() * 1000)
            run("control", "--devicename", before, "--onair", "false", "--timeout", "60s")
            run("control", "--devicename", after, "--onair", "true", "--timeout", "60s")
            time.sleep(8)
            heard.append({n: sorted({r["details"].get("volume_pct") for r in rows(n) if r["playback"]["to_ms"] > began + 500})
                          for n in ("d1", "d2")})
        assert all(volumes == [60] for h in heard for volumes in h.values()), heard
        print("PASS: in three handovers nobody heard any other volume", flush=True)

    def rows(name):
        lines = subprocess.run([str(CLI), "inspect", "streams", "--deviceid", ids[name], "--devicename", name], cwd=ROOT,
                               env=env, capture_output=True, text=True, timeout=60).stdout.splitlines()
        return [r for line in lines for r in events(json.loads(line)) if r["action"] == "playback"]

    def events(value):
        if isinstance(value, dict) and "action" in value:
            return [value]
        parts = value.values() if isinstance(value, dict) else value if isinstance(value, list) else []
        return [e for part in parts for e in events(part)]

    def sweep_levels():
        """How loud d2's microphone heard each Device's sweep, in dB."""
        before = (call("d2", "calibration_results")["session"] or {}).get("round")
        call("d2", "send", text="/calibrate")
        until("a calibration round", lambda: (call("d2", "calibration_results")["session"] or {}).get("round") not in (None, before), 75)
        pairs = call("d2", "calibration_results")["session"]["pairs"]
        return {n: next(p["level_db"] for p in pairs if p["output_device"] == ids[n] and p["output_channel"] == 1) for n in NAMES}

    def warned(text):
        return [m["text"] for m in call("d2", "snapshot")["messages"] if text in str(m["text"]) and "volume is" in str(m["text"])]

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "d0", "--createsession", "--reception", url, "--enable", "speaker,broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "d0", scalar=True)
        for seat, name in enumerate(NAMES[1:], 1):
            run("new", "device", "--devicename", name, "--joinsession", invitation, "--reception", url,
                "--enable", "speaker,broadcast", "--timeout", "60s", seat=seat)
        run("wait", "device", "--devicename", ",".join(NAMES), "--until", "ready", "--timeout", "60s")
        ids = {name: call(name, "snapshot")["device"] for name in NAMES}
        for name in NAMES:
            call(name, "preset", name="friendly")
        call("d0", "grant_privilege", device=ids["d1"], privilege="on_air")
        until("d1 may go on air", lambda: "on_air" in call("d1", "snapshot")["session"]["privileges"])
        run("control", "--devicename", "d0", "--onair", "true", "--timeout", "60s")
        until("d2 plays d0 at its 50 %", lambda: played("d2") == [50])
        run("control", "--devicename", "d1", "--onair", "true", "--timeout", "60s")
        until("a second broadcaster changes nothing", lambda: played("d2") == [50, 50], 45)
        print("PASS: going on air at 60% left the Session at 50%", flush=True)
        turn("d1", 40)
        until("d1's knob applies to both streams", lambda: played("d2") == [40, 40])
        until("also on d0, for its own broadcast too", lambda: played("d0") == [40, 40])
        until("web too, whose output d1 does not share", lambda: played("web") == [40, 40])
        until("d1 hears both through its own knob", lambda: played("d1") == [100, 100])
        turn("d0", 80)
        until("then d0's", lambda: played("d2") == [80, 80] and played("d1") == [80, 80] and played("d0") == [100, 100])
        until("web plays through d0's knob, so it is not applied twice", lambda: played("web") == [100, 100])
        print("PASS: the last knob turned on air set the volume of both streams on every Device", flush=True)

        loud = sweep_levels()
        turn("d0", 40)
        until("half the volume", lambda: played("d2") == [40, 40])
        quiet = sweep_levels()
        assert not warned("only"), warned("only")
        drop = {n: round(loud[n] - quiet[n], 1) for n in NAMES}
        # d0's own knob is half of what it was (6 dB in this room); the others play a quarter (12 dB).
        # web shares d0's knob, so its sweeps drop like d0's.
        assert all(abs(drop[n] - 6) < 0.5 for n in ("d0", "web")) and all(abs(drop[n] - 12) < 0.5 for n in ("d1", "d2")), (drop, loud, quiet)
        print(f"PASS: the sweeps followed the Session's volume: {drop} dB quieter", flush=True)

        turn("d0", 3)
        until("3 %", lambda: played("d2") == [3, 3])
        held = call("d2", "calibration_results")["session"]["round"]
        refused = subprocess.run([str(CLI), "call", "device", "--devicename", "d2", "--request", json.dumps({"method": "send", "text": "/calibrate"})],
                                 cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
        assert "at least 5%" in refused.stdout + refused.stderr, refused
        time.sleep(3)
        assert call("d2", "calibration_results")["session"]["round"] == held
        print("PASS: calibration does not start at 3%, and says why", flush=True)

        # Off air, each Device plays at its own knob: a very low one is told, but takes part.
        for name in ("d0", "d1"):
            run("control", "--devicename", name, "--onair", "false", "--timeout", "60s")
            turn(name, 60)
        turn("d2", 8)
        time.sleep(3)
        assert set(sweep_levels()) == set(NAMES) and warned("only 8%"), warned("volume")
        print("PASS: a Device at 8% took part and warned in Chat", flush=True)
        handover()
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
