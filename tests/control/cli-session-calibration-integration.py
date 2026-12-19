#!/usr/bin/env python3
"""Chat /calibrate runs one Session round on every consenting Device.

Three CLI Devices share a simulated room (room_engine.cpp: the real engine
core with a fake sound card, two outputs and one microphone each, 50 ms of
air). Calibration is turned off on the third. The first sends /calibrate.
Exactly the two consenting Devices must calibrate: each saves its own result
with 4 paths (2 Devices x 2 outputs), every path detected at the simulated
53 ms, and none from the refusing Device. The refusing Device saves nothing.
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
NAMES = ("first", "second", "refuser")
SIMULATED_MS = 53


def build_room_engine(out):
    """The engine core from source, as scripts/platforms/macOS/build-engine.sh builds it, with the fake sound card."""
    objects = sorted((ROOT / "native/audio_engine/core").glob("*.cpp"))
    deps = ROOT / "builds/intermediates/engine-deps/macOS"
    ei = subprocess.run(["erl", "-noshell", "-eval", 'io:format("~s",[code:lib_dir(erl_interface)]),halt().'],
                        capture_output=True, text=True, check=True).stdout
    subprocess.run(["xcrun", "clang++", "-std=c++17", "-O2", "-mmacosx-version-min=14.2",
                    "-I", ROOT / "native/audio_engine/core", "-I", deps / "include", "-I", f"{ei}/include",
                    HERE / "room_engine.cpp", *objects, "-L", deps / "lib", "-L", f"{ei}/lib",
                    *"-lFLAC -lsrtp2 -lsamplerate -ljuice -lcpptrace -ldwarf -lzstd -lz -lei".split(),
                    "-o", out], check=True, capture_output=True)


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-session-calibration-"))
    build_room_engine(home / "room_engine")
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(f"{{runtime,#{{clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, HOME=str(home), BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_AUDIO_ENGINE=str(home / "room_engine"), BA_TEST_ROOM=str(home / "room"))
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False, seat=None):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, capture_output=True, text=True, timeout=90,
                              env=env if seat is None else dict(env, BA_TEST_ROOM_SEAT=str(seat)))
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", NAMES[0], "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s", seat=0)
        invitation = run("get", "invitation", "--devicename", NAMES[0], scalar=True)
        for seat, name in enumerate(NAMES[1:], 1):
            run("new", "device", "--devicename", name, "--joinsession", invitation, "--reception", url,
                "--enable", "speaker", "--timeout", "60s", seat=seat)
        run("wait", "device", "--devicename", ",".join(NAMES), "--until", "ready", "--timeout", "60s")
        ids = {name: call(name, "snapshot")["device"] for name in NAMES}
        # Auto accept grants every use regardless of the choices, so all turn it off first.
        for name in NAMES:
            call(name, "auto_accept", enabled=False)
            call(name, "policy", key="calibration", value="no" if name == "refuser" else "always")
        call("first", "send", text="/calibrate")

        # Invitation 5 s, start 3 s later, 4 sweeps 3.5 s apart, analysis: under 40 s.
        results = {name: home / ".beamaudio" / f"session-{ids[name]}.json" for name in NAMES}
        deadline = time.monotonic() + 60
        while not (results["first"].exists() and results["second"].exists()):
            assert time.monotonic() < deadline, ("the consenting Devices did not both calibrate",
                                                 sorted(p.name for p in (home / ".beamaudio").glob("*")))
            time.sleep(1)
        time.sleep(3)  # the refuser has had every chance to join
        assert not results["refuser"].exists(), "the Device with calibration turned off calibrated"
        saved = {name: json.loads(results[name].read_text()) for name in ("first", "second")}
        assert saved["first"]["round"] == saved["second"]["round"], "the Devices ran different rounds"
        for name, result in saved.items():
            pairs = result["pairs"]
            outputs = sorted((p["output_device"], p["output_channel"]) for p in pairs)
            expected = sorted((ids[d], ch) for d in ("first", "second") for ch in (1, 2))
            assert outputs == expected, (name, "measured the wrong outputs", outputs)
            for p in pairs:
                assert p["detected"] and abs(p["arrival_ms"] - SIMULATED_MS) < 1, (name, p)
            print(f"{name}: {len(pairs)} paths, arrivals "
                  f"{min(p['arrival_ms'] for p in pairs):.2f}-{max(p['arrival_ms'] for p in pairs):.2f} ms")
        print("PASS: 2 of 3 Devices calibrated; the Device with calibration turned off took no part")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
