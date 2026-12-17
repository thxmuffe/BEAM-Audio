#!/usr/bin/env python3
"""The synth's random tone sequence reaches a listener intact.

Two real CLI Devices: a sender whose broadcast is the synth and a listener with
null output that records its speaker mix. The sender's synth plays a random 3 s
sequence (tones of 200-800 ms, 500-3000 Hz in 100 Hz steps). The recording must
hold the same tones in the same order, each within 20 ms of its length, with no
missing frames or late packets. No acoustics: speakers and a microphone come next.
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
from tone_analysis import read_wav, tones_in

CLI = ROOT / "scripts/cli/beamaudio"
RESPONSE_MS = 200


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-synth-tones-"))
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

    def stream():
        rows = call("listener", "audio_streams")["speakers"]
        assert len(rows) == 1, rows
        return rows[0]

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "sender", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "sender", scalar=True)
        # A fixed Response time: an Automatic one settling mid-recording skips audio by design.
        call("sender", "offset", offset_ms=RESPONSE_MS)
        run("new", "device", "--devicename", "listener", "--joinsession", invitation,
            "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "sender,listener", "--until", "ready", "--timeout", "60s")
        run("control", "--devicename", "sender", "--onair", "true", "--timeout", "60s")
        run("wait", "device", "--devicename", "listener", "--until", "audio-flowing", "--timeout", "60s")
        deadline = time.monotonic() + 15
        while stream()["delay_ms"] != RESPONSE_MS:
            assert time.monotonic() < deadline, ("the listener never took the fixed Response time", stream())
            time.sleep(.5)
        time.sleep(2)
        recording = home / "listener.wav"
        call("listener", "record_speaker", path=str(recording))
        before = stream()
        sequence = [(t["hz"], t["ms"]) for t in call("sender", "synth_tones")["tones"]]
        time.sleep(3 + RESPONSE_MS / 1000 + 2)  # the sequence, the Response time and a margin
        recorded = call("listener", "record_speaker_stop")
        after = stream()
        heard = tones_in(*read_wav(recording))
        print("Played:", sequence)
        print("Heard: ", heard)
        changes = {k: after[k] - before[k] for k in after if isinstance(after[k], int) and k in before and after[k] != before[k]}
        print("Recorder:", recorded)
        print("Listener counters during the recording:", changes)
        assert [h[0] for h in heard] == [hz for hz, _ in sequence], "the tones differ"
        assert all(abs(h[1] - ms) <= 20 for h, (_, ms) in zip(heard, sequence)), "a tone's length differs by more than 20 ms"
        for key in ("missing_frames", "late"):
            assert after[key] == before[key], (key, before, after)
        print(f"PASS: {len(sequence)} tones arrived in order, each within 20 ms of its length; "
              "no missing frames or late packets")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
