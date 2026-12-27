#!/usr/bin/env python3
"""When one of two Devices on air is gone, the other returns to full level.

Real CLI Devices: two senders on air with the synth and a listener with null
output. Two streams get 1/sqrt(2) each (-3 dB). One sender quits; the
listener's mix must be back at 0 dB within 3 s, long before the lost stream
itself is given up. Then the others leave, each within 2 s.
"""
import time

import swarm_tests
from cli_session import cli_session, SYNTH


def main():
    with cli_session("mix-leave", runtime=SYNTH) as cli:
        run, call, wait = cli.run, cli.call, cli.wait

        def mix():
            streams = call("listener", "audio_streams")
            return streams["mix_gain_cdb"], len(streams["speakers"])

        cli.create("s1", "broadcast")
        for name, enable in (("s2", "broadcast"), ("listener", "speaker")):
            cli.join(name, enable)
        cli.ready("s1", "s2", "listener")
        call("s1", "offset", offset_ms=200)
        cli.grant("s1", "s2")
        for name in ("s1", "s2"):
            cli.on_air(name)
        wait("two streams never mixed", 40, mix, lambda m: abs(m[0] + 301) <= 5)
        run("kill", "device", "--devicename", "s2", "--yes")
        gone = time.monotonic()
        wait("the remaining stream stayed turned down", 30, mix, lambda m: m[0] == 0)
        seconds = time.monotonic() - gone
        print(f"back at full level after {seconds:.1f} s, with {mix()[1]} streams still open", flush=True)
        assert seconds <= 3, f"the remaining stream stayed turned down for {seconds:.1f} s"
        print("PASS: a Device that quits no longer turns the others down", flush=True)
        for name in ("listener", "s1"):  # playing, and on air
            started = time.monotonic()
            call(name, "leave_session")
            seconds = time.monotonic() - started
            assert seconds <= 2, f"{name} took {seconds:.1f} s to leave"
            print(f"{name} left in {seconds:.1f} s", flush=True)
        print("PASS: a Device leaves its Session at once", flush=True)


if __name__ == "__main__":
    main()
