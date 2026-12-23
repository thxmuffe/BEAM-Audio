#!/usr/bin/env python3
"""Opt-in measurements through beamaudio only; two Devices, no audio hardware."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/Reception"))
import local_reception

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix="ba-measurements-") as directory:
    env = dict(os.environ, BA_CLI_HOME=directory, BA_DEFAULT_SETTINGS="")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    reception = local_reception.start_reception(port)

    def run(*args, code=0):
        done = subprocess.run([str(CLI), *args], env=env, cwd=ROOT, capture_output=True, text=True, timeout=40)
        assert done.returncode == code, (args[:3], done.stdout, done.stderr)
        if code == 0 and "--all-pages" in args:
            return [json.loads(line) for line in done.stdout.splitlines()]
        return json.loads(done.stdout if code == 0 else done.stderr)

    def call(name, method, **kw):
        return run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kw)))

    def measure(*args, code=0):
        return run("measure", "--devicename", "measured", *args, code=code)

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", "measured", "--createsession", "--reception", url, "--timeout", "30s")
        denied = measure("--start", code=1)
        assert denied["error"] == "Waiting for this Device's approval in Requests.", denied
        call("measured", "policy", key="inspect", value="always")
        assert measure()["state"] == "not_started"
        first = measure("--start", "--interval", "25")
        assert "Stop" in measure("--read", "--all-pages", code=2)["error"]
        marker = {"frequency_hz": 1000, "description": "calibration reference 🎵"}
        measure("--record", "--name", "calibration.reference", "--value", json.dumps(marker, ensure_ascii=False))
        invitation = call("measured", "invitation")["result"]
        run("new", "device", "--devicename", "peer", "--joinsession", invitation,
            "--reception", url, "--timeout", "30s")
        private_text = "measurement-payload-must-not-be-recorded"
        call("measured", "send", text=private_text)
        deadline = time.monotonic() + 15
        while True:
            preview = measure("--read", "--limit", "250")
            names = {r["name"] for r in preview["records"]}
            if {"sample", "network.send", "network.receive", "calibration.reference"} <= names:
                break
            assert time.monotonic() < deadline, names
            time.sleep(.1)
        # Gossip stays proportional to membership changes: three Devices that
        # joined and then idle exchange tens of envelopes, not thousands.
        def network():
            total = measure("--read")["run"]["records"]
            page = measure("--read", "--after", str(max(0, total - 20)), "--limit", "20")
            return [r for r in page["records"] if r["name"] == "sample"][-1]["value"]["network"]
        run("new", "device", "--devicename", "third", "--joinsession", invitation,
            "--reception", url, "--timeout", "30s")
        time.sleep(3)
        joined = network()
        assert joined["sent"] <= 60 and joined["received"] <= 60, ("gossip after three Devices joined", joined)
        time.sleep(5)
        idle = network()
        assert idle["received"] - joined["received"] <= 15 and idle["sent"] - joined["sent"] <= 15, (
            "gossip while idle for 5 s", joined, idle)
        status = run("status", "--json")
        assert {row["name"] for row in status} >= {"measured", "peer", "third"} and all(r["running"] for r in status), status
        assert next(r for r in status if r["name"] == "measured")["devices"] == 3, status
        # beamaudio config set: runtime key (restart needed), live debug, and the Mac file.
        changed = run("config", "set", "audio_packet_wait_experiment", "true", "--devicename", "measured")
        assert changed["device"]["scope"] == "runtime" and changed["device"]["restart_required"] is True, changed
        got = run("config", "get", "audio_packet_wait_experiment", "--devicename", "measured")
        assert got["value"] is True, got
        run("config", "set", "debug", "true", "--devicename", "measured")
        assert call("measured", "debug")["result"] is True
        fake = Path(tempfile.mkdtemp())
        mac_env = dict(env, HOME=str(fake))
        done = subprocess.run([str(CLI), "config", "set", "debug", "true", "--mac", "--devicename", "no-such"],
                              cwd=ROOT, env=mac_env, capture_output=True, text=True, timeout=60)
        written = fake / "Library/Application Support/beam-audio/devices/AVOIN/device.config"
        assert done.returncode == 0 and "{debug,true}." in written.read_text(), (done.stdout, done.stderr)
        # beamaudio measure --counters (alias: statistics) reports every Device of the Session with its totals.
        stats = run("measure", "--counters", "--devicename", "measured", "--wait", "5s")
        assert stats["reporting"] == 3 and len(stats["devices"]) == 3, stats
        assert set(stats["totals"]) >= {"packets", "missing_frames", "primary_changes"}, stats
        stopped = measure("--stop")
        assert stopped["state"] == "stopped"
        count = stopped["runs"][0]["records"]
        pages = measure("--read", "--run", first["id"], "--limit", "20", "--all-pages")
        assert len(pages) > 1 and pages[-1]["eof"]
        assert all(not p["eof"] and len(p["records"]) == 20 for p in pages[:-1])
        rows = [row for page in pages for row in page["records"]]
        assert len(rows) == count
        assert [r["sequence"] for r in rows] == list(range(1, count + 1))
        assert any(r["name"] == "calibration.reference" and r["value"] == marker for r in rows)
        samples = [r for r in rows if r["name"] == "sample"]
        assert len(samples) >= 2
        assert {"audio", "clock", "network", "runtime", "scheduled_monotonic_us"} <= samples[-1]["value"].keys()
        assert samples[-1]["value"]["audio"]["state"] == "unavailable"  # never started an engine
        assert private_text not in json.dumps(rows)
        call("peer", "send", text="after measurement stop")
        assert measure("--read")["run"]["records"] == count
        second = measure("--start", "--sources", "runtime")
        assert second["id"] != first["id"]
        measure("--stop")
        assert measure("--read", "--run", first["id"])["run"]["records"] == count
        run("kill", "device", "--devicename", "measured")
        run("new", "device", "--devicename", "measured", "--timeout", "30s")
        call("measured", "policy", key="inspect", value="always")
        assert measure()["state"] == "not_started"
        assert "No measurements" in measure("--read", "--run", first["id"], code=1)["error"]
        print(f"PASS: approved opt-in sampling, send/receive metadata, {count} volatile records, "
              "custom values, pagination, stop retention, Device-kill cleanup and bounded gossip after three Devices join")
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], env=env, cwd=ROOT,
                       capture_output=True, timeout=40)
        reception.terminate()
        reception.wait(timeout=10)
