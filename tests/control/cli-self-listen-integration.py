#!/usr/bin/env python3
"""An on-air Device with its speaker on plays its own broadcast stream.

One real CLI Device with synth broadcast, null output, and speaker enabled.
Going on air opens a local speaker for its own SSRC; the synth's tone sequence
plays through the normal receive buffer one Response time after its start.
Muting the speaker or going off air closes that local speaker.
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

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")
RESPONSE_MS = 200


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-self-listen-"))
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

    def wait_speaker(present, ssrc=None):
        deadline = time.monotonic() + 20
        while True:
            stats = call("sender", "audio_streams")
            speakers = stats.get("speakers", [])
            if present:
                if len(speakers) == 1 and (ssrc is None or speakers[0]["ssrc"] == ssrc) and speakers[0].get("packets", 0) > 0:
                    return speakers[0]
            elif speakers == []:
                return None
            assert time.monotonic() < deadline, ("unexpected speaker state", present, ssrc, stats)
            time.sleep(0.5)

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "sender", "--createsession", "--reception", url,
            "--enable", "broadcast,speaker", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "sender", scalar=True)
        call("sender", "offset", offset_ms=RESPONSE_MS)
        run("new", "device", "--devicename", "listener", "--joinsession", invitation,
            "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "sender,listener", "--until", "ready", "--timeout", "60s")
        run("control", "--devicename", "sender", "--onair", "true", "--timeout", "60s")

        deadline = time.monotonic() + 20
        while True:
            captures = call("sender", "audio_streams").get("captures", [])
            if len(captures) == 1:
                ssrc = captures[0]["ssrc"]
                break
            assert time.monotonic() < deadline, ("capture never started", captures)
            time.sleep(0.5)

        speaker = wait_speaker(True, ssrc)
        deadline = time.monotonic() + 15
        while speaker["delay_ms"] != RESPONSE_MS:
            assert time.monotonic() < deadline, ("local speaker never took the fixed Response time", speaker)
            time.sleep(0.5)
            speaker = wait_speaker(True, ssrc)

        recording = home / "self.wav"
        call("sender", "record_speaker", path=str(recording))
        played = call("sender", "synth_tones")
        time.sleep(0.5 + 4 + RESPONSE_MS / 1000 + 2)
        call("sender", "record_speaker_stop")

        job = call("sender", "analyse_tones", path=str(recording), tones=played["tones"],
                   session_ns=played["session_ns"])
        found = call("sender", "analysis_result", id=job["id"])
        arrival_ms = found["arrival_ms"]
        assert all(abs(t["dbfs"] + 12) <= 1 and t["snr_db"] >= 40 for t in found["tones"]), ("a tone is missing or weak", found["tones"])
        assert abs(arrival_ms - RESPONSE_MS) < 1, ("the sequence did not play one Response time after its start", arrival_ms)

        call("sender", "speaker_mute", muted=True)
        wait_speaker(False)
        call("sender", "speaker_mute", muted=False)
        wait_speaker(True, ssrc)
        run("control", "--devicename", "sender", "--onair", "false", "--timeout", "60s")
        wait_speaker(False)

        print(f"PASS: on-air Device opened its own speaker (SSRC {ssrc}) and played {len(played['tones'])} tones "
              f"at {arrival_ms:.2f} ms (Response time {RESPONSE_MS} ms); mute and off-air closed it")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
