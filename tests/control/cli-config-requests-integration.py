#!/usr/bin/env python3
"""A host asks every Device to change its settings from Chat.

Three real CLI Devices with null output: the creator, one in Friendly (it
follows at once) and one that is asked first. A Device without the right to
give rights cannot ask, and nobody can ask for the microphone.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
import local_reception
from local_sntp import SntpServer

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-config-requests-"))
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(
        "{runtime,#{broadcast_capture_source => <<\"synth\">>,audio_output => null,"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings))
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(target, method, **kwargs):
        reply = run("call", "device", "--devicename", target, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def wait(what, seconds, read, done):
        deadline = time.monotonic() + seconds
        while not done(value := read()):
            assert time.monotonic() < deadline, (what, value)
            time.sleep(.5)
        return value

    def policies(name):
        return call(name, "snapshot")["configuration"]["policies"]

    def requests(name):
        return [r for r in call(name, "snapshot")["configuration"]["requests"] if r["key"] == "config_requests"]

    def chat(name):
        return [m["text"] for m in call(name, "snapshot")["messages"]]

    def refused(name, text):
        reply = subprocess.run([str(CLI), "call", "device", "--devicename", name, "--request",
                                json.dumps({"method": "send", "text": text})],
                               cwd=ROOT, env=env, capture_output=True, text=True, timeout=90)
        assert "error" in (reply.stdout + reply.stderr).lower(), (text, reply.stdout, reply.stderr)

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "host", "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", "host", scalar=True)
        for name in ("open", "careful"):
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", "speaker", "--timeout", "60s")
        run("wait", "device", "--devicename", "host,open,careful", "--until", "ready", "--timeout", "60s")
        call("open", "preset", name="friendly")
        call("careful", "preset", name="strict")
        assert policies("open")["config_requests"] == "always" and policies("careful")["config_requests"] == "no"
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
        call("host", "send", text="/volume 85%")
        wait("the volume request had no answer", 15, lambda: chat("host"),
             lambda lines: "plays on a speaker without a volume control" in lines)
        # An on-air right is enough to ask for a speaker. Null output has none outside.
        call("host", "grant_privilege", device=call("open", "snapshot")["device"], privilege="on_air")
        wait("no on_air right", 20, lambda: call("open", "snapshot")["session"]["privileges"], lambda held: "on_air" in held)
        refused("open", "/volume 50%")
        call("open", "send", text="/speaker external")
        wait("the speaker request had no answer", 15, lambda: chat("open"),
             lambda lines: any(l.startswith(("has no external speaker", "could not play")) for l in lines))
        print("PASS: every change is asked, a refusal is kept, and the host hears each answer", flush=True)
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
