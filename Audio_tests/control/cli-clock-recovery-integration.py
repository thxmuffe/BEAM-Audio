#!/usr/bin/env python3
"""A sender whose engine clock is hours off Session time recovers by itself.

Two real CLI Devices: a sender (the synth's tone as broadcast) and a listener. Once audio plays,
the sender engine's clock map is moved 6 h 48 min into the past, as a host clock
that stopped during sleep leaves it. Every packet is then stamped hours old. At
its next UTC reading the sender must notice, re-anchor, and the listener must
play again without anyone restarting an app. No audio hardware, no OS clock change.

Then the listener, which plays but captures nothing, loses 140 s the same way
(a Mac that slept with its microphone off). It must step back too, not slew for days.
"""
import time

import swarm_tests
from cli_session import cli_session, SYNTH

SHIFT_MS = -24484000  # what the iPhone measurement showed: 6 h 48 min
RESPONSE_MS = 200
SLEEP_MS = -140000  # what a Mac's 140 s sleep left Mac Web's engine (2026-12-20)


def main():
    with cli_session("clock-recovery", runtime=SYNTH, BA_ENGINE_TEST_HOOKS="1") as cli:
        run, call, wait = cli.run, cli.call, cli.wait

        def stream():
            rows = call("listener", "audio_streams")["speakers"]
            assert len(rows) == 1, rows
            return rows[0]

        def stepped(name):
            return "Audio clock stepped by" in (cli.devices / name / "runtime.log").read_text(errors="replace")

        cli.create("sender", "broadcast")
        cli.join("listener", "speaker")
        cli.ready("sender", "listener")
        cli.on_air("sender")
        run("wait", "device", "--devicename", "listener", "--until", "audio-flowing", "--timeout", "60s")
        # A fixed Response time: an Automatic one reacting to the shifted
        # readings is a different question from re-anchoring the clock.
        call("sender", "offset", offset_ms=RESPONSE_MS)
        wait("the listener never took the fixed Response time", 30, stream, lambda s: s["delay_ms"] == RESPONSE_MS)
        time.sleep(2)
        before = stream()
        assert before["packets"] > 0 and before["late"] == 0, before

        call("sender", "test_clock_shift", ms=SHIFT_MS)

        # The sender notices at its next reading and re-anchors; the listener plays again.
        time.sleep(1)
        wait("the listener never played again after the clock shift", 30, stream, lambda s: s["packets"] > before["packets"] + 100)
        settled = stream()
        time.sleep(3)
        after = stream()
        assert after["packets"] > settled["packets"] + 100, ("audio stopped again", settled, after)
        assert after["late"] - settled["late"] <= 5, ("packets keep arriving late", settled, after)
        assert stepped("sender"), "the sender did not report re-anchoring its clock"

        assert not stepped("listener")
        call("listener", "test_clock_shift", ms=SLEEP_MS)
        wait("a Device that captures nothing never re-anchored a 140 s clock gap", 30, lambda: stepped("listener"))
        print("PASS: a sender clock 6 h 48 min off Session time was re-anchored at the next UTC reading; "
              f"the listener played again ({after['packets'] - before['packets']} packets since the shift); "
              "a listener that captures nothing re-anchored a 140 s gap")


if __name__ == "__main__":
    main()
