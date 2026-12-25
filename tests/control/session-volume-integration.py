#!/usr/bin/env python3
"""One volume for the whole Session: a volume key pressed on any Device moves it
a step for everyone, wherever that Device's own volume is. Music and
calibration's sweeps play at it, and calibration does not start below 5 %.

Three Devices with simulated sound cards (room_engine.cpp); d0 is on air."""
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

NAMES = ["d0", "d1", "d2"]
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
                              env=dict(env, BA_TEST_ROOM_SEAT=str(seat)))
        assert done.returncode == 0, (command[:3], done.stderr[-800:], done.stdout[-300:])
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(who, method, **kwargs):
        reply = run("call", "device", "--devicename", who, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def press(name, volume):
        """Presses name's volume keys until its own volume is here."""
        with open(home / "room", "r+b") as room:
            room.seek(SOUND + 4 * NAMES.index(name))
            room.write(struct.pack("f", volume / 100))

    def all_play(percent, streams=1):
        return lambda: all(played(n) == [percent] * streams for n in NAMES)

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

    def volumes(name):
        """Every volume at which name has played anything."""
        return [r["details"]["volume_pct"] for r in rows(name) if r["details"].get("volume_pct") is not None]

    def handover(percent):
        """One Device leaves the air and another takes over: the volume stays."""
        heard = []
        for before, after in (("d0", "d1"), ("d1", "d0"), ("d0", "d1")):
            began = int(time.time() * 1000)
            run("control", "--devicename", before, "--onair", "false", "--timeout", "60s")
            run("control", "--devicename", after, "--onair", "true", "--timeout", "60s")
            time.sleep(8)
            heard.append(sorted({r["details"].get("volume_pct") for r in rows("d2") if r["playback"]["to_ms"] > began + 500}))
        assert all(volumes == [percent] for volumes in heard), heard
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
        time.sleep(1.5)
        press("d2", 20)
        time.sleep(1.5)
        assert {call(n, "snapshot")["session_volume"] for n in NAMES} == {None}, "a press before anyone is on air"
        run("control", "--devicename", "d0", "--onair", "true", "--timeout", "60s")
        until("everyone plays d0 at its own volume, whatever theirs", all_play(50))
        assert all(set(volumes(n)) == {50} for n in NAMES), {n: volumes(n) for n in NAMES}
        print("PASS: the Session's volume is undefined until d0 goes on air, then d0's own, from the first sound", flush=True)
        time.sleep(1.5)  # a volume read right after an output opened is no press
        press("d2", 45)  # from 20: four steps
        until("a Device that is not on air turns everyone up", all_play(75))
        press("d1", 100)  # from 60: six steps
        until("another one up again, but never past full", all_play(100))
        press("d0", 18.75)  # from 50: five steps
        until("the one on air too, and it hears the same", all_play(69))
        assert {call(n, "snapshot")["session_volume"] for n in NAMES} == {69}
        press("d1", 100)
        until("a press counts also when d1's own volume is already full", all_play(75))
        print("PASS: every Device's keys moved the volume of everyone, from where it stood", flush=True)

        loud = sweep_levels()
        press("d0", 0.001)  # three steps: d0's own volume ends at silence
        until("three steps down", all_play(56))
        press("d0", 18.75)
        until("and up", all_play(75))
        press("d1", 75)
        until("four steps down on d1", all_play(50))
        quiet = sweep_levels()
        assert not warned("only"), warned("only")
        drop = {n: round(loud[n] - quiet[n], 1) for n in NAMES}
        # 75 to 50 % is 7 dB for everyone; d1's own volume went down 2.5 dB too.
        assert all(abs(drop[n] - 7) < 0.5 for n in ("d0", "d2")) and abs(drop["d1"] - 9.5) < 0.5, (drop, loud, quiet)
        print(f"PASS: the sweeps followed the Session's volume: {drop} dB quieter", flush=True)

        press("d1", 25)  # eight steps
        until("silence", all_play(0))
        held = call("d2", "calibration_results")["session"]["round"]
        refused = subprocess.run([str(CLI), "call", "device", "--devicename", "d2", "--request", json.dumps({"method": "send", "text": "/calibrate"})],
                                 cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
        assert "at least 5%" in refused.stdout + refused.stderr, refused
        time.sleep(3)
        assert call("d2", "calibration_results")["session"]["round"] == held
        print("PASS: calibration does not start at 0%, and says why", flush=True)

        press("d1", 100)  # twelve steps
        until("loud again", all_play(75))
        press("d2", 8)  # from 45: six steps
        until("d2's own volume very low", all_play(38))
        assert set(sweep_levels()) == set(NAMES) and warned("only 8%"), warned("volume")
        print("PASS: a Device at 8% took part and warned in Chat", flush=True)
        handover(38)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
