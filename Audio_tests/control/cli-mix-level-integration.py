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
import math
from pathlib import Path
import struct
import time

import swarm_tests
from cli_session import cli_session, SYNTH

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
    with cli_session("mix-level", runtime=SYNTH) as cli:
        call, wait = cli.call, cli.wait

        def playing(count):
            wait(f"the listener never mixed {count}", 60, lambda: call("listener", "audio_streams")["speakers"],
                 lambda rows: len(rows) == count and all(r["delay_ms"] == RESPONSE_MS for r in rows))

        def measure(on_air, method, name):
            # One synth call tells Session time (it starts 500 ms from now); every
            # sender then plays at one later Session time, recorded on its own.
            asked = time.monotonic()
            start = call(on_air[0], method)["session_ns"] + 8_000_000_000
            time.sleep(max(0, asked + 0.5 + SEQUENCE_S + RESPONSE_MS / 1000 + 1 - time.monotonic()))
            recording = cli.home / f"{name}.wav"
            call("listener", "record_speaker", path=str(recording))
            for sender in on_air:
                call(sender, method, session_ns=start)
            time.sleep(max(0, asked + 0.5 + 8 + SEQUENCE_S + RESPONSE_MS / 1000 + 1.5 - time.monotonic()))
            call("listener", "record_speaker_stop")
            return level(recording)

        senders = ["s1", "s2", "s3", "s4"]
        cli.create("s1", "broadcast")
        call("s1", "offset", offset_ms=RESPONSE_MS)
        for sender in senders[1:]:
            cli.join(sender, "broadcast")
        cli.join("listener", "speaker")
        cli.ready(*senders, "listener")
        # Only the Session's creator may go on air until it grants the others.
        for sender in senders[1:]:
            cli.grant("s1", sender)
        results = {}
        for count in (1, 2, 4):
            for sender in senders[:count]:
                cli.on_air(sender)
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


if __name__ == "__main__":
    main()
