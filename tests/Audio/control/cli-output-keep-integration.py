#!/usr/bin/env python3
"""A Device's output stays open while its speaker is on in a live Session.

Two real CLI Devices with a null output, and nobody on air. The listener's speaker
is on: its engine must open the output and keep it running, silent, so that an
iPhone app in the background or an attached Bluetooth speaker does not go to
sleep. The sender's speaker is off: its output stays closed. Muting the
listener closes its output; unmuting opens it again.
"""
import time

import swarm_tests
from cli_session import cli_session


def main():
    with cli_session("output-keep", runtime="audio_output => null") as cli:
        call = cli.call

        def output(name):
            try:
                stats = call(name, "audio_streams")
            except AssertionError:
                return 0, False  # no engine running: no output
            return stats.get("output_rate", 0), stats.get("output_kept", False)

        def kept(want, what):
            return cli.wait(what, 20, lambda: output("listener"), lambda o: (o[0] > 0 and o[1]) == want)[0]

        cli.create("sender")
        cli.join("listener", "speaker")
        cli.ready("sender", "listener")

        rate = kept(True, "the listener's speaker is on but its output is not kept open")
        assert output("sender")[0] == 0, ("the sender's speaker is off but its output is open", output("sender"))
        time.sleep(3)
        assert output("listener")[0] > 0, "the kept output closed by itself"

        call("listener", "speaker_mute", muted=True)
        kept(False, "muting the speaker did not close the kept output")
        call("listener", "speaker_mute", muted=False)
        kept(True, "unmuting the speaker did not open the output again")
        print(f"PASS: with its speaker on and nobody on air, the listener kept its output open ({rate} Hz); "
              "the sender's stayed closed; muting closed it and unmuting opened it again")


if __name__ == "__main__":
    main()
