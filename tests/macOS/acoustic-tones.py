#!/usr/bin/env python3
"""The synth's random tone sequence through a real speaker and microphone.

Manual test (macOS, run by hand): it PLAYS TONES ALOUD through this Mac's speakers
and records them with its microphone (the engine needs microphone permission).
Keep the room fairly quiet and the volume moderate.

    sender      broadcast is the synth (fixed 200 ms Response time)
    speaker     plays the sender through the Mac's speakers; excludes the microphone Device
    microphone  publishes this Mac's microphone
    recorder    null output, records what it hears; excludes the sender, so only the microphone
    synth_tones the sender's synth plays a random 4 s sequence (30-80 ms tones, 100-10000 Hz)

Each round plays 3 sequences; each recording is analysed by the recorder Device
(analyse_tones, native/analysis) while the next one plays, then the test waits
for all three. A sequence is scheduled at a Session time and found by
cross-correlation with the synth's own samples: its arrival, minus two Response
times, is the air plus the latency the Devices do not compensate. Each tone's
level at its own frequency is printed (the speaker, room and microphone's
frequency response); at least 80% must be 10 dB above the room. The round's
mean error is charged to the speaker (output_correction) and the next round
measures again, until the mean is within 1 ms (at most 3 rounds).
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

CLI = ROOT / "scripts/cli/beamaudio"
RESPONSE_MS = 200
SEQUENCE_MS = 4000
PLAYS = 3    # per round, averaged
ROUNDS = 3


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
        run("wait", "device", "--devicename", "sender,speaker,recorder", "--until", "ready", "--timeout", "60s")
        # The microphone Device is ready only once its capture runs, which needs it live (and permission).
        call("microphone", "microphone_live", enabled=True)
        try:
            run("wait", "device", "--devicename", "microphone", "--until", "ready", "--timeout", "30s")
        except AssertionError as error:
            print("UNAVAILABLE: the microphone did not start (permission or device?)", error)
            sys.exit(2)
        ids = {name: call(name, "snapshot")["device"] for name in names.split(",")}
        # No feedback: the speaker never plays the microphone; the recorder hears only the microphone.
        call("speaker", "exclude", device=ids["microphone"], excluded=True)
        call("recorder", "exclude", device=ids["sender"], excluded=True)
        run("control", "--devicename", "sender", "--onair", "true", "--timeout", "60s")
        run("wait", "device", "--devicename", "speaker", "--until", "audio-flowing", "--timeout", "60s")
        # A listen that reaches the microphone Device before it is ready to provide is
        # refused and retried a second later; the CLI wait stops at that refusal.
        for attempt in range(3):
            try:
                run("wait", "device", "--devicename", "recorder", "--until", "audio-flowing", "--timeout", "60s")
                break
            except AssertionError as error:
                print(f"The recorder's wait stopped (attempt {attempt + 1}):", error.args[0][1].strip())
                time.sleep(2)
        else:
            print("UNAVAILABLE: the microphone's stream never reached the recorder")
            sys.exit(2)
        # The synth's 440 Hz tone plays from on air until its first command: keep that short.
        time.sleep(.5)

        def play(name):
            """Records one sequence and starts its analysis at once; returns the analysis id."""
            recording = home / f"recorder-{name}.wav"
            call("recorder", "record_speaker", path=str(recording))
            played = call("sender", "synth_tones", ms=SEQUENCE_MS)
            time.sleep(.5 + SEQUENCE_MS / 1000 + 2 * RESPONSE_MS / 1000 + 1)  # lead, sequence, two Response times, margin
            call("recorder", "record_speaker_stop")
            return call("recorder", "analyse_tones", path=str(recording), tones=played["tones"],
                        session_ns=played["session_ns"])["id"]

        def measure(round_):
            """PLAYS sequences, each analysed while the next one plays; the mean error."""
            ids = [play(f"{round_}-{n}") for n in range(1, PLAYS + 1)]
            errors = []
            for n, id_ in enumerate(ids, 1):
                found = call("recorder", "analysis_result", id=id_)
                # Scheduled at T: the speaker plays it at T + Response time, the microphone's
                # stream is played at the recorder one more Response time later. The rest is
                # the air and what the Devices do not compensate (output and input latency).
                errors.append(round(found["arrival_ms"] - 2 * RESPONSE_MS, 2))
                tones = found["tones"]
                heard = [t for t in tones if t["snr_db"] >= 10]
                levels = sorted(tones, key=lambda t: t["hz"])
                print(f"[{round_}.{n}] {len(heard)}/{len(tones)} tones 10 dB above the room; dBFS by frequency: "
                      + " ".join(f"{t['hz']}:{t['dbfs']}" for t in levels))
                if len(heard) < .8 * len(tones):
                    print("FAIL: fewer than 80% of the tones were heard")
                    sys.exit(1)
            mean = sum(errors) / len(errors)
            print(f"[{round_}] arrival minus two Response times: {errors} ms; mean {mean:+.2f}, "
                  f"spread {max(errors) - min(errors):.2f} ms")
            return mean

        # Calibration: charge the mean error to the speaker and measure again, until
        # the mean arrival is within 1 ms of the scheduled time (at most ROUNDS rounds).
        correction = 0.0
        for round_ in range(1, ROUNDS + 1):
            mean = measure(round_)
            if abs(mean) <= 1:
                print(f"PASS: correction {correction:+.2f} ms; the mean arrival is {mean:+.2f} ms from the "
                      f"scheduled time after {round_} rounds")
                break
            correction = round(correction + mean, 2)
            call("speaker", "output_correction", ms=correction)
            print(f"Speaker output correction set to {correction:+.2f} ms")
        else:
            print(f"FAIL: the mean arrival is still more than 1 ms off after {ROUNDS} rounds")
            sys.exit(1)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
