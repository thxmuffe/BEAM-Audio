#!/usr/bin/env python3
"""A host asks every Device to change its settings from Chat.

Three real CLI Devices with null output: the creator, one in Friendly (it
follows at once) and one that is asked first. A Device without the right to
give rights cannot ask, and nobody can ask for the microphone.
"""
import time

from cli_session import cli_session, SYNTH


def main():
    with cli_session("config-requests", runtime=SYNTH) as cli:
        call, wait = cli.call, cli.wait

        def policies(name):
            return call(name, "snapshot")["configuration"]["policies"]

        def requests(name):
            return [r for r in call(name, "snapshot")["configuration"]["requests"] if r["key"] == "config_requests"]

        def chat(name):
            return [m["text"] for m in call(name, "snapshot")["messages"]]

        def refused(name, text):
            reply = cli.api(name, "send", text=text)
            assert reply["error"], (text, reply)

        cli.create("host", "speaker")
        for name in ("open", "careful"):
            cli.join(name, "speaker")
        cli.ready("host", "open", "careful")
        call("open", "preset", name="friendly")
        call("careful", "preset", name="strict")
        # Friendly asks about changes to settings; this Device chooses to accept them.
        assert policies("open")["config_requests"] == "ask" and policies("careful")["config_requests"] == "no"
        call("open", "policy", key="config_requests", value="always")
        # Strict refuses changes from others. Choosing Ask shows each one.
        call("host", "send", text="/config auto-approve: location")
        wait("the Friendly Device did not follow", 15, lambda: policies("open"), lambda p: p["location"] == "always")
        time.sleep(2)
        assert policies("careful")["location"] == "ask" and not requests("careful")
        call("careful", "policy", key="config_requests", value="ask")

        refused("careful", "/friendly")
        refused("host", "/config auto-approve: microphone")

        # Friendly Devices follow at once; the others show the request and wait.
        call("open", "policy", key="calibration", value="ask")
        call("host", "send", text="/config auto-approve: calibration, speaker")
        wait("the Friendly Device did not follow", 15, lambda: policies("open"),
             lambda p: p["calibrate_speaker"] == "always" and p["calibrate_microphone"] == "always")
        asked = wait("the careful Device was not asked", 15, lambda: requests("careful"), lambda r: len(r) == 1)[0]
        assert asked["wants"] == "always approve calibration, speaker", asked
        assert policies("careful")["calibrate_speaker"] == "ask"
        print("PASS: a Friendly Device follows at once, another one asks its user", flush=True)

        # Each change is asked again; declining changes nothing.
        call("careful", "answer_consent", key="config_requests", id=asked["id"], allow=True)
        wait("approval was not applied", 10, lambda: policies("careful"), lambda p: p["calibrate_speaker"] == "always")
        call("host", "send", text="/friendly")
        asked = wait("the second request was not asked", 15, lambda: requests("careful"), lambda r: len(r) == 1)[0]
        call("careful", "answer_consent", key="config_requests", id=asked["id"], allow=False)
        time.sleep(2)
        assert call("careful", "snapshot")["configuration"]["preset"] != "friendly" and not requests("careful")
        assert call("host", "snapshot")["configuration"]["preset"] == "friendly"
        wait("the host did not hear the answers", 15, lambda: chat("host"), lambda lines:
             "agreed to always approve calibration, speaker" in lines and "declined to switch to the Friendly settings" in lines)
        # That made "open" Friendly again, which asks about changes: accept them again.
        call("open", "policy", key="config_requests", value="always")
        call("host", "send", text="/volume 85%")
        wait("the volume request had no answer", 15, lambda: chat("host"),
             lambda lines: "plays on a speaker without a volume control" in lines)
        # An on-air right is enough to ask for a speaker. Null output has none outside.
        cli.grant("host", "open")
        refused("open", "/volume 50%")
        # The host is Friendly too, and it is the one that answers this.
        call("host", "policy", key="config_requests", value="always")
        call("open", "send", text="/speaker external")
        wait("the speaker request had no answer", 15, lambda: chat("open"),
             lambda lines: any(l.startswith(("has no external speaker", "could not play")) for l in lines))
        print("PASS: every change is asked, a refusal is kept, and the host hears each answer", flush=True)


if __name__ == "__main__":
    main()
