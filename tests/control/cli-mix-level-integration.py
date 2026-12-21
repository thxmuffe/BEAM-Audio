#!/usr/bin/env python3
"""The listener's level stays the same as broadcasts join, and peaks never clip.

Real CLI Devices: up to four senders whose broadcast is the synth, and one
listener with null output that records its speaker mix. With 1, 2 and 4 on
air, every sender plays at the same Session time:
- different random tone sequences (uncorrelated, like different music): the
  mix's power must stay within 1.5 dB of one sender's;
- the same sweep (correlated, sample-aligned, the worst case for peaks): no
  sample may pass the limiter's ceiling, and the level may rise (in phase,
  equal power adds 3 dB per doubling).
Each sender plays at the synth's -12 dBFS. No acoustics.
"""
import json
import math
import os
from pathlib import Path
import shutil
import socket
import struct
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
SEQUENCE_S = 4
CEILING_DBFS = -0.9   # the limiter holds peaks at -1 dBFS; a little margin for its knee


def samples(path):
    """An IEEE float WAV (record_speaker's): the samples, all channels together."""
    data = Path(path).read_bytes()
    at, out, rate, channels = 12, None, 0, 0
    while at + 8 <= len(data):
        tag, size = data[at:at + 4], struct.unpack_from("<I", data, at + 4)[0]
        if tag == b"fmt ":
            channels, rate = struct.unpack_from("<HI", data, at + 10)
        elif tag == b"data":
            out = struct.unpack_from(f"<{size // 4}f", data, at + 8)
        at += 8 + size + (size & 1)
    return out, rate, channels


def level(path):
    """Mean power over the sequence (dBFS; silence around it adds nothing) and the peak."""
    values, rate, channels = samples(path)
    energy = sum(v * v for v in values)
    power = energy / (SEQUENCE_S * rate * channels)
    peak = max(abs(v) for v in values)
    return 10 * math.log10(power) if power > 0 else -200.0, 20 * math.log10(peak) if peak > 0 else -200.0


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-mix-level-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(
        "{runtime,#{broadcast_capture_source => <<\"synth\">>,audio_output => null,"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings))
    (home / "devices").mkdir(mode=0o700)
    senders = ["s1", "s2", "s3", "s4"]

    def run(*command, scalar=False):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def playing(count):
        deadline = time.monotonic() + 60
        while True:
            rows = call("listener", "audio_streams")["speakers"]
            if len(rows) == count and all(r["delay_ms"] == RESPONSE_MS for r in rows):
                return
            assert time.monotonic() < deadline, ("the listener never mixed", count, rows)
            time.sleep(.5)

    def measure(on_air, method, name):
        # One synth call tells Session time (it starts 500 ms from now); every
        # sender then plays at one later Session time, recorded on its own.
        asked = time.monotonic()
        start = call(on_air[0], method)["session_ns"] + 8_000_000_000
        time.sleep(max(0, asked + 0.5 + SEQUENCE_S + RESPONSE_MS / 1000 + 1 - time.monotonic()))
        recording = home / f"{name}.wav"
        call("listener", "record_speaker", path=str(recording))
        for sender in on_air:
            call(sender, method, session_ns=start)
        time.sleep(max(0, asked + 0.5 + 8 + SEQUENCE_S + RESPONSE_MS / 1000 + 1.5 - time.monotonic()))
        call("listener", "record_speaker_stop")
        return level(recording)

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "s1", "--createsession", "--reception", url,
            "--enable", "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "s1", scalar=True)
        call("s1", "offset", offset_ms=RESPONSE_MS)
        for sender in senders[1:]:
            run("new", "device", "--devicename", sender, "--joinsession", invitation,
                "--reception", url, "--enable", "broadcast", "--timeout", "60s")
        run("new", "device", "--devicename", "listener", "--joinsession", invitation,
            "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", ",".join(senders + ["listener"]), "--until", "ready", "--timeout", "90s")
        # Only the Session's creator may go on air until it grants the others.
        for sender in senders[1:]:
            call("s1", "grant_privilege", device=call(sender, "snapshot")["device"], privilege="on_air")
            deadline = time.monotonic() + 10
            while "on_air" not in call(sender, "snapshot")["session"]["privileges"]:
                assert time.monotonic() < deadline, ("no on_air privilege", sender)
                time.sleep(.2)
        results = {}
        for count in (1, 2, 4):
            for sender in senders[:count]:
                run("control", "--devicename", sender, "--onair", "true", "--timeout", "60s")
            playing(count)
            time.sleep(2)
            on_air = senders[:count]
            results[count] = {"different": measure(on_air, "synth_tones", f"tones-{count}"),
                              "same": measure(on_air, "synth_sweep", f"sweep-{count}")}
            print(f"{count} on air: different tones {results[count]['different'][0]:.1f} dBFS power, "
                  f"peak {results[count]['different'][1]:.1f}; same sweep {results[count]['same'][0]:.1f} dBFS power, "
                  f"peak {results[count]['same'][1]:.1f}", flush=True)
        one = results[1]["different"][0]
        for count, result in results.items():
            assert abs(result["different"][0] - one) <= 1.5, \
                f"{count} different broadcasts are {result['different'][0] - one:+.1f} dB from one"
            for kind in ("different", "same"):
                assert result[kind][1] <= CEILING_DBFS, f"{count} on air ({kind}): peak {result[kind][1]:.1f} dBFS"
        changes = ", ".join("%d: %+.1f dB" % (c, r["different"][0] - one) for c, r in results.items())
        print(f"PASS: with 1, 2 and 4 on air the mix of different broadcasts stays within 1.5 dB of one "
              f"({changes}); no peak passes {CEILING_DBFS} dBFS, in phase or not")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
