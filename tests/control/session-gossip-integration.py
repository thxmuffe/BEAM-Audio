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

ROOT = Path(__file__).resolve().parents[2]


class Runtime:
    def __init__(self, paths, seed=None, state=None, executable=None, extra_env=None):
        env = dict(os.environ)
        # Never load app identities or remembered memberships/subscriptions.
        for key in ("BA_STATE_DIR",):
            env.pop(key, None)
        self.state = tempfile.TemporaryDirectory() if state is None else None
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


def wait(runtime, predicate):
    deadline = time.monotonic() + 25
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
        wait(a, lambda s: all(d["connected"] for d in s["reception"]["connections"].values()))
        invitation = a.request("invite")["value"]
        assert b.request("join", invitation=invitation, reception=args.url)["ok"]
        wait(b, lambda s: s["membership"]["state"] == "authorized")
        # A peer is routable only once both see each other present.
        for local, remote in ((a, b), (b, a)):
            wait(local, lambda s: remote.identity["id"] in s["membership"]["participants"])
        for local, remote in ((a, b), (b, a)):
            peer = remote.identity["id"]
            wait(local, lambda s: peer in s["heard"])
            # The peer's name arrives as its signed promise, by digest exchange,
            # and gossip has a direct path: Reception carried only its setup.
            wait(local, lambda s: peer in s["membership"].get("device_facts", {}))
            deadline = __import__("time").time() + 20
            while local.request("direct").get(peer, {}).get("state") != "connected" or \
                    local.request("direct")[peer]["received"] == 0:
                assert __import__("time").time() < deadline, local.request("direct")
                __import__("time").sleep(0.2)
            # A signed read and its signed answer blocks (ba_reads).
            caps = local.request("capabilities", peer=peer)
            assert caps.get("ok") and len(caps["value"]["instance"]) == 32 and caps["value"]["device_name"], caps
        # A network change on a: every gossip path is set up again at once
        # (controller offers, controlled restarts) and carries datagrams again.
        counts = {r: r.request("direct")[o.identity["id"]]["received"] for r, o in ((a, b), (b, a))}
        assert a.request("api", request={"method": "network_changed"}) is not None
        deadline = __import__("time").time() + 30
        for local, remote in ((a, b), (b, a)):
            peer = remote.identity["id"]
            while not (local.request("direct").get(peer, {}).get("state") == "connected" and
                       local.request("direct")[peer]["received"] > counts[local]):
                assert __import__("time").time() < deadline, local.request("direct")
                __import__("time").sleep(0.2)
        assert a.request("capabilities", peer=b.identity["id"])["ok"]
        before = b.request("snapshot")["rejected"]
        assert a.request("attack", peer=b.identity["id"]) == {"ok": True}
        wait(b, lambda s: s["rejected"] >= before + 3)
        assert a.request("capabilities", peer=b.identity["id"])["ok"]
        for runtime in runtimes:
            s = runtime.request("snapshot")
            assert s["node"] == "nonode@nohost" and s["nodes"] == []
            assert set(["ba_saved_sessions", "ba_device_config", "ba_reception_sup", "ba_sessions", "ba_settings", "ba_permission_pg"]) <= set(s["children"])
        print("PASS: Session over real Reception, gossiped Device promises on a direct path, paths set up again after a network change, a signed read answered in blocks, forged and uninvited records refused")
    finally:
        for runtime in runtimes:
            runtime.close()


if __name__ == "__main__":
    main()
