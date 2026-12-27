#!/usr/bin/env python3
"""A Device off the air is shown off the air by the others.

Three real CLI Devices with null output. The creator takes the on-air right from the one on air: it stops
wanting to be on air and stays off when the right returns. Then it is killed on air and started again: the
others' old promise of its broadcast is taken back.
"""
import time

import swarm_tests
from cli_session import cli_session, SYNTH


def main():
    with cli_session("off-air", runtime=SYNTH) as cli:
        run, call, wait = cli.run, cli.call, cli.wait

        def offers(name, device):
            return [o for o in call(name, "snapshot")["audio"]["offers"] if o["device"] == device]

        cli.create("creator", "speaker")
        def go_on_air():
            cli.on_air("mac")
            for name in ("creator", "phone"):
                wait(f"{name} never saw the broadcast", 20, lambda: offers(name, mac), bool)

        def off_air(what, seconds=10):
            for name in ("creator", "phone"):
                wait(f"{what}: {name} still shows it on air", seconds, lambda: offers(name, mac), lambda o: not o)

        cli.join("mac", "speaker")
        cli.join("phone", "speaker")
        cli.ready("creator", "mac", "phone")
        mac = call("mac", "snapshot")["device"]
        cli.grant("creator", "mac")
        go_on_air()

        call("creator", "take_privilege", device=mac, privilege="on_air")
        off_air("right taken")
        wait("it still wants to be on air", 5, lambda: call("mac", "snapshot"),
             lambda s: not s["consent"]["broadcast"] and s["handler"]["audio"]["broadcast"]["state"] == "disabled")
        cli.grant("creator", "mac")
        time.sleep(3)
        off_air("right returned", 1)
        print("PASS: taking the on-air right takes the Device off air, and it stays off when the right returns", flush=True)

        go_on_air()
        run("kill", "device", "--devicename", "mac", "--yes")
        cli.join("mac", "speaker")
        assert call("mac", "snapshot")["device"] == mac
        off_air("killed on air and started again", 20)
        print("PASS: a Device killed on air is shown off air once it is back", flush=True)


if __name__ == "__main__":
    main()
