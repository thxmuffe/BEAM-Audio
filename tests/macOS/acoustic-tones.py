#!/usr/bin/env python3
"""The synth's random tone sequence through a real speaker and microphone.

Manual test (macOS, run by hand): it PLAYS TONES ALOUD through this Mac's speakers
and records them with its microphone (the engine needs microphone permission).
Keep the room fairly quiet and the volume moderate.

    sender      broadcast is the synth (fixed 200 ms Response time)
    speaker     plays the sender through the Mac's speakers; excludes the microphone Device
    microphone  publishes this Mac's microphone
    recorder    null output, records what it hears; excludes the sender, so only the microphone
    synth_tones the sender's synth plays a random 3 s sequence (200-800 ms tones, 500-3000 Hz)

The recording must hold the same tones in the same order. Each tone's length
and level through the air are reported; lengths must be within 40 ms.
Exit 0 passed, 1 failed, 2 unavailable (no microphone audio: permission or device).

Usage: python3 tests/macOS/acoustic-tones.py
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
sys.path.insert(0, str(ROOT / "tests/control")), sys.path.insert(0, str(ROOT / "tests/Reception"))
import local_reception
from local_sntp import SntpServer
from tone_analysis import read_wav, tones_in

CLI = ROOT / "scripts/cli/beamaudio"
RESPONSE_MS = 200


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-acoustic-tones-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    (home / "devices").mkdir(mode=0o700)

    def settings(output):
        path = home / f"{output}.config"
        path.write_text(f"{{runtime,#{{broadcast_capture_source => <<\"synth\">>,audio_output => {output},"
                        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
        return dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(path))
    env, speaker_env = settings("null"), settings("device")

    def run(*command, scalar=False, env=env):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "sender", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "sender", scalar=True)
        call("sender", "offset", offset_ms=RESPONSE_MS)
        for name, capability, device_env in (("speaker", "speaker", speaker_env), ("microphone", "mic", env),
                                             ("recorder", "speaker", env)):
            run("new", "device", "--devicename", name, "--joinsession", invitation, "--reception", url,
                "--enable", capability, "--timeout", "60s", env=device_env)
        names = "sender,speaker,microphone,recorder"
        run("wait", "device", "--devicename", names, "--until", "ready", "--timeout", "60s")
        ids = {name: call(name, "snapshot")["device"] for name in names.split(",")}
        # No feedback: the speaker never plays the microphone; the recorder hears only the microphone.
        call("speaker", "exclude", device=ids["microphone"], excluded=True)
        call("recorder", "exclude", device=ids["sender"], excluded=True)
        run("control", "--devicename", "sender", "--onair", "true", "--timeout", "60s")
        call("microphone", "microphone_live", enabled=True)
        run("wait", "device", "--devicename", "speaker", "--until", "audio-flowing", "--timeout", "60s")
        try:
            run("wait", "device", "--devicename", "recorder", "--until", "audio-flowing", "--timeout", "60s")
        except AssertionError as error:
            print("UNAVAILABLE: no microphone audio reached the recorder (microphone permission?)", error)
            sys.exit(2)
        time.sleep(2)
        recording = home / "recorder.wav"
        call("recorder", "record_speaker", path=str(recording))
        sequence = [(t["hz"], t["ms"]) for t in call("sender", "synth_tones")["tones"]]
        time.sleep(3 + 2 * RESPONSE_MS / 1000 + 2)  # the sequence, two Response times (speaker, microphone), a margin
        call("recorder", "record_speaker_stop")
        heard = tones_in(*read_wav(recording))
        print("Played:", sequence)
        print("Heard (hz, ms, dBFS):", heard)
        if [h[0] for h in heard] != [hz for hz, _ in sequence]:
            print("FAIL: the tones differ")
            sys.exit(1)
        lengths = [h[1] - ms for h, (_, ms) in zip(heard, sequence)]
        print("Length through the air minus played, ms:", lengths)
        if any(abs(d) > 40 for d in lengths):
            print("FAIL: a tone's length differs by more than 40 ms")
            sys.exit(1)
        print(f"PASS: {len(sequence)} tones heard through the speaker and microphone in order, "
              f"lengths within {max(abs(d) for d in lengths)} ms; levels {[h[2] for h in heard]} dBFS")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
