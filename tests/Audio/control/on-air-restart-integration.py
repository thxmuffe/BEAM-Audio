#!/usr/bin/env python3
"""A Device that restarts goes on air again if it was on air, and stays off air
if its user had taken it off. Two silent Devices with a synth for a source."""
import time

import swarm_tests
from cli_session import SYNTH, cli_session


def streaming(cli, name):
    """A stream of name's is open and connected to a neighbour."""
    graph = cli.api(name, "connection_graph").get("result", {})
    return any(edge.get("provider_endpoint", {}).get("open") and edge["provider_endpoint"].get("connected")
               for edge in graph.get("stream_graph", {}).get("edges", []))


def restart(cli, name):
    cli.run("stop", "device", "--devicename", name)
    cli.run("new", "device", "--devicename", name, "--timeout", "60s")
    cli.ready(name)


def main():
    with cli_session("on-air-restart", runtime=SYNTH) as cli:
        cli.create("d0", "broadcast")
        cli.join("d1", "speaker")
        cli.ready("d0", "d1")
        cli.on_air("d0")
        restart(cli, "d0")
        cli.wait("d0 did not go back on air", 90, lambda: streaming(cli, "d0"))
        print("PASS: on air again after a restart", flush=True)
        cli.on_air("d0", False)
        restart(cli, "d0")
        time.sleep(20)
        assert not streaming(cli, "d0")
        print("PASS: off air stays off air", flush=True)


if __name__ == "__main__":
    main()
