#!/usr/bin/env python3
"""A Device without a calibration controller plays in a neighbour's round and nothing more.

Two CLI Devices share the simulated room of cli-session-calibration-integration.py.
The second runs with calibration_controller set to none. The first one's
/calibrate hears both of its outputs; the second records nothing, sends an
empty result, keeps its delay and cannot start a round itself.
"""
import importlib
import time

import swarm_tests
from cli_session import cli_session

rounds = importlib.import_module("cli-session-calibration-integration")


def main():
    with cli_session("calibration-playback", room=True) as cli:
        run, call = cli.run, cli.call

        def chat(name):
            return [str(m.get("text")) for m in call(name, "snapshot").get("messages", [])]

        cli.create("full", "speaker")
        cli.join("plain", "speaker", BA_TEST_ROOM_SEAT="1", ERL_FLAGS="-ba_device calibration_controller none")
        cli.ready("full", "plain")
        time.sleep(5)  # the neighbour path settles
        for name in ("full", "plain"):
            call(name, "policy", key="calibration", value="always")
        plain = call("plain", "snapshot")["device"]
        before = call("plain", "calibration_results")
        assert before["session"] is None, before

        result = run("calibrate", "all", "full")
        heard = [p for p in result["pairs"] if p["output_device"] == plain]
        assert sorted(p["output_channel"] for p in heard) == [1, 2] and all(p["detected"] for p in heard), result["pairs"]
        assert all(abs(p["arrival_ms"] - rounds.SIMULATED_MS - rounds.APART_MS) < 1 for p in heard), heard
        cli.wait("the plain Device never finished", 20, lambda: chat("plain"),
                 lambda lines: any("finished speaker-only calibration" in t for t in lines))
        assert any("playing calibration sweeps without recording" in t for t in chat("plain")), chat("plain")
        peers = {q["device"]: q["pairs"] for q in call("full", "calibration_results")["session"]["peers"]}
        assert peers == {plain: []}, peers
        after = call("plain", "calibration_results")
        assert (after["session"], after["applied"]) == (None, before["applied"]), (before, after)
        print("PASS: the plain Device's outputs were measured; it recorded nothing and kept its delay", flush=True)

        refused = cli.api("plain", "send", text="/calibrate")["error"]
        assert "cannot start or configure a round" in refused, refused
        assert call("full", "calibration_results")["session"]["round"] == result["round"]
        print("PASS: the plain Device cannot start a round")


if __name__ == "__main__":
    main()
