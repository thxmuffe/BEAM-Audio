#!/usr/bin/env python3
"""Check grant and on_air rights across a change of broadcaster."""
import swarm_tests
from cli_session import cli_session, SYNTH


def main(check=None, sender_env=None):
    with cli_session("response-rights", runtime=SYNTH) as cli:
        run, call, wait = cli.run, cli.call, cli.wait

        def policy(name):
            return call(name, "snapshot")["clock"]["offset_policy"]

        cli.create("creator", "speaker", **(sender_env or {}))
        for name, enable in (("mac", "broadcast,speaker"), ("phone", "speaker")):
            cli.join(name, enable, **(sender_env if name == "mac" and sender_env else {}))
        cli.ready("creator", "mac", "phone")
        rights = cli.grant("creator", "mac")
        assert "grant" not in rights, rights
        cli.on_air("mac")
        if check:
            return check(run, call, wait, policy)
        call("creator", "offset", offset_ms=350)
        wait("grant setting not received", 5, lambda: policy("mac"),
             lambda p: not p["automatic"] and p["offset_ms"] == 350)
        run("kill", "device", "--devicename", "creator", "--yes")
        call("mac", "offset", offset_ms=500)
        wait("on_air setting not received", 5, lambda: policy("phone"),
             lambda p: not p["automatic"] and p["offset_ms"] == 500)
        print("PASS: on_air can change the manual setting after the grant holder leaves")


if __name__ == "__main__":
    main()
