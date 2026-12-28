#!/usr/bin/env python3
"""A changed Response time is heard at once, by everyone.

Real CLI Devices: one on air (the synth), two listeners with null output. A
fixed value must reach both listeners' speakers within a second. The
times include starting the CLI, measured on its own and subtracted.
"""
import threading
import time

import swarm_tests
from cli_session import cli_session, SYNTH


def main(check_steps=None, sender_env=None):
    with cli_session("response-now", runtime=SYNTH) as cli:
        call, wait = cli.call, cli.wait

        def delays():
            found = {}
            def read(name):
                found[name] = [r["delay_ms"] for r in call(name, "audio_streams")["speakers"]]
            threads = [threading.Thread(target=read, args=(n,)) for n in ("l1", "l2")]
            [t.start() for t in threads], [t.join() for t in threads]
            return found["l1"] + found["l2"]

        def change(value, done, limit=20):
            """Seconds until both listeners play at it, less one CLI call each way."""
            call("s1", "offset", offset_ms=value, ack_only=True)
            sent = time.monotonic()
            while not done(now := delays()):
                assert time.monotonic() - sent < limit, (value, now)
            return max(0, time.monotonic() - sent - cost), now

        cli.create("s1", "broadcast", **(sender_env or {}))
        for name in ("l1", "l2"):
            cli.join(name, "speaker")
        cli.ready("s1", "l1", "l2")
        cli.on_air("s1")
        call("s1", "offset", offset_ms=700)
        wait("no playback", 40, delays, lambda d: d == [700, 700])
        time.sleep(8)  # they have measured their delays
        started = time.monotonic()
        delays()
        cost = time.monotonic() - started
        slow = []
        for value in (300, 900, 400):
            seconds, _ = change(value, lambda d: d == [value, value])
            print(f"fixed {value} ms: both listeners after {seconds:.2f} s", flush=True)
            slow += [seconds] if seconds > 1 else []
        if check_steps:
            check_steps(change, slow)
        assert not slow, f"changes took up to {max(slow):.1f} s"
        print("PASS: fixed settings reach all listeners within a second", flush=True)


if __name__ == "__main__":
    main()
