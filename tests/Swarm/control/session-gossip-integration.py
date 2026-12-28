"""Two disposable, non-distributed BEAM runtimes over the existing Reception Reception."""
import argparse
from collections import deque
import json
import os
from pathlib import Path
import queue
import secrets
import shutil
import subprocess
import threading
import tempfile
import time
import sys

ROOT = Path(__file__).resolve().parents[3]


class Runtime:
    def __init__(self, paths, seed=None, state=None, executable=None, extra_env=None):
        env = dict(os.environ)
        # Never load app identities or remembered memberships/subscriptions.
        for key in ("BA_STATE_DIR",):
            env.pop(key, None)
        self.state = tempfile.TemporaryDirectory(ignore_cleanup_errors=True) if state is None else None
        env["BA_STATE_DIR"] = state or self.state.name
        self.seed = seed or secrets.token_hex(32).upper()
        env["BA_IDENTITY_SEED"] = self.seed
        env.update(extra_env or {})
        self.messages = queue.Queue()
        self.process = subprocess.Popen(
            [executable or shutil.which("erl"), "+S", "2", "-noshell", "-pa", *map(str, paths),
             "-s", "ba_session_probe", "main"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=env, text=True, encoding="utf-8")
        self.stderr_lines=deque(maxlen=32)
        self.stderr_bytes=0
        threading.Thread(target=self.drain_stderr,daemon=True).start()
        threading.Thread(target=self.read, daemon=True).start()
        self.identity = self.messages.get(timeout=10)

    def drain_stderr(self):
        # A child must never block because its test harness left stderr unread.
        # Keep a bounded tail in memory; do not print transport credentials.
        for line in self.process.stderr:
            self.stderr_bytes+=len(line.encode('utf-8'))
            self.stderr_lines.append(line[-512:])

    def read(self):
        for line in self.process.stdout:
            try:
                self.messages.put(json.loads(line))
            except json.JSONDecodeError:
                if os.getenv("BA_TEST_VERBOSE"):
                    print(line.rstrip(),file=sys.stderr)

    def request(self, op, **fields):
        self.process.stdin.write(json.dumps(dict(op=op, **fields)) + "\n")
        self.process.stdin.flush()
        try:
            reply=self.messages.get(timeout=10)
        except queue.Empty as exc:
            raise TimeoutError(f'No reply to {op}; runtime exit={self.process.poll()}; stderr bytes drained={self.stderr_bytes}') from exc
        return reply

    def close(self):
        if self.process.poll() is not None:
            return
        self.process.stdin.close()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def wait(runtime, predicate, seconds=25):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        snapshot = runtime.request("snapshot")
        if predicate(snapshot):
            return snapshot
        time.sleep(0.1)
    raise AssertionError("State did not converge: " + json.dumps(snapshot))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="wss://beamaudio.onrender.com/reception")
    args = parser.parse_args()
    # Uses the same real Reception as the apps; does not start a separate service or GUI.
    paths = list((ROOT / "builds/intermediates/control/default/lib").glob("*/ebin"))
    assert paths, "Run rebar3 compile in the BEAM-Audio root first"
    output = ROOT / "builds/intermediates/session-control-check"
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([shutil.which("erlc"), "-Werror", "-o", str(output),
                    str(Path(__file__).with_name("ba_session_probe.erl"))], check=True)
    runtimes = []
    try:
        for _ in range(2):
            runtimes.append(Runtime([output, *paths]))
        a, b = runtimes
        assert a.request("create", receptions=[args.url])["ok"]
        # A sleeping Render instance takes up to about a minute to wake.
        wait(a, lambda s: all(d["connected"] for d in s["reception"]["connections"].values()), 90)
        invitation = a.request("invite")["value"]
        assert b.request("join", invitation=invitation, reception=args.url)["ok"]
        wait(b, lambda s: s["membership"]["state"] == "authorized")
        # A peer is routable only once both see each other present.
        for local, remote in ((a, b), (b, a)):
            wait(local, lambda s: remote.identity["id"] in s["membership"]["participants"])
        def connected(local, peer):
            deadline = time.monotonic() + 25
            while local.request("direct").get(peer, {}).get("state") != "connected":
                assert time.monotonic() < deadline, local.request("direct")
                time.sleep(0.1)

        # Six different playback promises; a round announces the next one.
        STEPS = [(False, False, False), (True, False, False), (False, True, False), (True, True, False), (True, False, True), (True, True, True)]

        def fresh_round(step):
            for local, remote in ((a, b), (b, a)):
                connected(local, remote.identity["id"])
            playing, failed, started = STEPS[step - 1]
            for local, remote in ((a, b), (b, a)):
                peer = remote.identity["id"]
                before = local.request("direct")[peer]["received"]
                assert remote.request("announce", step=step)["ok"]
                deadline = time.monotonic() + 25
                while local.request("playback_values").get(peer) != {"playing": playing, "failed": failed, "started": started}:
                    assert time.monotonic() < deadline, local.request("playback_values")
                    time.sleep(0.1)
                assert local.request("direct")[peer]["received"] > before

        # No periodic network traffic is needed to exercise a healthy path.
        fresh_round(2)
        for local, remote in ((a, b), (b, a)):
            caps = local.request("capabilities", peer=remote.identity["id"])
            assert caps.get("ok") and len(caps["value"]["instance"]) == 32 and caps["value"]["device_name"], caps
        # The network notification sets up paths, not a replay of old records.
        assert a.request("api", request={"method": "network_changed"}) is not None
        fresh_round(3)
        assert a.request("capabilities", peer=b.identity["id"])["ok"]
        before = b.request("snapshot")["rejected"]
        assert a.request("attack", peer=b.identity["id"]) == {"ok": True}
        wait(b, lambda s: s["rejected"] >= before + 3)
        assert a.request("capabilities", peer=b.identity["id"])["ok"]
        for runtime in runtimes:
            s = runtime.request("snapshot")
            assert s["node"] == "nonode@nohost" and s["nodes"] == []
            assert set(["swarm_saved_sessions", "swarm_device_config", "swarm_reception_sup", "swarm_sessions_sup", "swarm_settings", "swarm_permission_pg"]) <= set(s["children"])
        print("PASS: Session over real Reception, gossiped Device promises on a direct path, paths set up again after a network change, a signed read answered in blocks, forged and uninvited records refused")
    finally:
        for runtime in runtimes:
            runtime.close()


if __name__ == "__main__":
    main()
