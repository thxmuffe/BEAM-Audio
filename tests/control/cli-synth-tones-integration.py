#!/usr/bin/env python3
"""The synth's random tone sequence reaches a listener intact.

Two real CLI Devices: a sender whose broadcast is the synth and a listener with
null output that records its speaker mix. The sender's synth plays a random 4 s
sequence (tones of 30-80 ms, 100-10000 Hz in 100 Hz steps) scheduled 500 ms
ahead. The recording must play it one Response time after that start (within
1 ms) and hold each tone in its own slot at the synth's -12 dBFS (within 1 dB),
with no missing frames or late packets. Then a 20-20000 Hz sweep: its impulse
response must have one peak, one Response time after its start (within 1 ms),
and every 1/3-octave band from 40 Hz to 16 kHz within 1 dB of what was played.
The Device's analysis (analyse_tones, analyse_sweep; native/analysis) measures it. No acoustics: see
tests/macOS/acoustic-tones.py for a speaker and a microphone.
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
        capture_before = call("sender", "audio_streams")["captures"]
        played = call("sender", "synth_tones")
        sequence = [(t["hz"], t["ms"]) for t in played["tones"]]
        time.sleep(.5 + 4 + RESPONSE_MS / 1000 + 2)  # the lead, the sequence, the Response time and a margin
        recorded = call("listener", "record_speaker_stop")
        after = stream()
        capture_after = call("sender", "audio_streams")["captures"]
        # Scheduled at Session time T, the listener plays it at T + Response time.
        job = call("listener", "analyse_tones", path=str(recording), tones=played["tones"],
                   session_ns=played["session_ns"])
        found = call("listener", "analysis_result", id=job["id"])
        arrival_ms = found["arrival_ms"]
        print("Played:", sequence)
        print("Heard (hz, dBFS, dB above the silence before):", [(t["hz"], t["dbfs"], t["snr_db"]) for t in found["tones"]])
        changes = {k: after[k] - before[k] for k in after if isinstance(after[k], int) and k in before and after[k] != before[k]}
        print("Recorder:", recorded)
        print("Listener counters during the recording:", changes)
        # Each tone at the synth's -12 dBFS in its own slot: none missing, cut short or out of order.
        assert all(abs(t["dbfs"] + 12) <= 1 and t["snr_db"] >= 40 for t in found["tones"]), "a tone is missing or weak"
        print(f"Arrival after the scheduled start: {arrival_ms:.2f} ms (Response time {RESPONSE_MS} ms)")
        assert abs(arrival_ms - RESPONSE_MS) < 1, "the sequence did not play one Response time after its start"
        assert len(capture_after) == 1 and capture_after[0]["jumps"] == capture_before[0]["jumps"], \
            ("the synth's capture jumped", capture_before, capture_after)
        for key in ("missing_frames", "late"):
            assert after[key] == before[key], (key, before, after)
        # The same for a sweep: its impulse response has one peak, one Response time after
        # the start, and the path neither boosts nor cuts any band.
        recording = home / "listener-sweep.wav"
        call("listener", "record_speaker", path=str(recording))
        swept = call("sender", "synth_sweep")
        time.sleep(.5 + swept["ms"] / 1000 + RESPONSE_MS / 1000 + 2)
        call("listener", "record_speaker_stop")
        job = call("listener", "analyse_sweep", path=str(recording), f1=swept["f1"], f2=swept["f2"],
                   ms=swept["ms"], session_ns=swept["session_ns"])
        response = call("listener", "analysis_result", id=job["id"])
        bands = [(b["hz"], b["db"]) for b in response["bands"]]
        print(f"Sweep: arrival {response['arrival_ms']:.3f} ms, strongest peak {response['strongest_after_ms']} ms "
              f"after the direct, {response['ir_snr_db']} dB above the noise; bands (Hz, dB): {bands}")
        assert abs(response["arrival_ms"] - RESPONSE_MS) < 1, "the sweep did not play one Response time after its start"
        assert response["strongest_after_ms"] == 0, "the impulse response has a later, stronger peak"
        assert all(abs(db) <= 1 for hz, db in bands if 40 <= hz <= 16000), "a band is boosted or cut by more than 1 dB"
        print(f"PASS: {len(sequence)} tones arrived in their slots at -12 dBFS (within 1 dB), "
              f"{arrival_ms - RESPONSE_MS:+.2f} ms from the scheduled time; no missing frames or late packets")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
