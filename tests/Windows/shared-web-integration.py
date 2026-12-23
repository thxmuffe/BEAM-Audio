"""Exercise the Windows public CLI, shared web UI and local Reception.
Build OpenSound (build) first. All identities/state disposable.
Optional --invitation-file checks admission to a supplied Session without chat.
"""
from pathlib import Path
import argparse, importlib.util, json, os, re, secrets, socket, subprocess, tempfile, time
import urllib.request

CORE = Path(__file__).resolve().parents[2]
PRODUCT = Path(os.environ.get("OPENSOUND_ROOT", CORE.parent / "OpenSound"))
APP = PRODUCT / "builds/Windows/OpenSound"
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))
CLI = CORE / "scripts/cli/beamaudio.cmd"

class Device:
    def __init__(self, directory, *, assets=None):
        self.directory = directory
        self.state = directory / "devices/web"
        directory.mkdir(parents=True, exist_ok=True)
        settings = directory / "device.config"
        if not settings.exists():
            settings.write_text("{runtime,#{clock_reference => system}}.\n")
        self.env = dict(os.environ, BA_CLI_HOME=str(directory / "devices"), BA_DEFAULT_SETTINGS=str(settings))
        self.cli("new", "device", "--web-assets", str(assets or APP / "assets"),
                 "--web-port", "0", "--timeout", "30s")
        self.url = self.cli("web", "--no-open", "--web-port", "0")
        self.token = self.get("/api/session")["token"]

    def cli(self, *args):
        result = subprocess.run([str(CLI), *args, "--devicename", "web", "--json"], cwd=CORE,
            env=self.env, capture_output=True, text=True, encoding="utf-8", timeout=65)
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)

    def get(self, path):
        with HTTP.open(self.url + path, timeout=5) as response:
            return json.load(response)

    def req(self, method, **values):
        return self.cli("call", "device", "--request", json.dumps(dict(method=method, **values)))

    def wait(self, predicate, seconds=35, **values):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            state = self.req("snapshot", **values)
            if predicate(state): return state
            time.sleep(.25)
        # Deliberately exclude invitations, credentials and chat from failures.
        raise AssertionError(json.dumps(summary(state)))

    def close(self):
        if (self.directory / "devices/web/running.json").exists():
            self.cli("stop", "device", "--timeout", "15s")


def summary(state):
    return dict(state=state.get("session", {}).get("state"),
                connection=state.get("connection"),
                devices=[dict(local=d.get("local"), state=d.get("state")) for d in state.get("devices", [])],
                receptions=[dict(connected=d.get("connected"), error=d.get("error"), diagnostics=d.get("diagnostics"))
                       for d in state.get("receptions", {}).get("receptions", {}).values()])


def connected(state):
    return len(state.get("devices", [])) >= 2 and all(d["state"] == "authorized" for d in state["devices"])


def browser_lifetime(directory):
    state = directory / "lifetime"
    state.mkdir()
    env = dict(os.environ, BA_CLI_HOME=str(state))
    # Reproduce an externally terminated Device, without touching user state.
    stale = state / "OpenSound"
    stale.mkdir()
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
    (stale / "running.json").write_text(json.dumps(dict(name="OpenSound", instance=secrets.token_hex(16).upper(), port=port)))
    def cli(*args):
        r = subprocess.run([str(CLI), *args, "--json"], cwd=CORE, env=env, capture_output=True, text=True, timeout=65)
        assert r.returncode == 0, r.stderr
        return json.loads(r.stdout)
    try:
        first = cli("ui", "--no-open", "--web-port", "0")
        snapshot = cli("inspect", "device")
        assert first.startswith("http://127.0.0.1:")
        assert cli("ui", "--no-open") == first, "UI started a duplicate Device"
        assert cli("inspect", "device")["device"] == snapshot["device"]
    finally:
        cli("stop", "device", "--timeout", "15s")
    assert (stale / "device.config").exists(), "Stop did not save Device settings"
    print("PASS: --ui recovers stale endpoint; repeat --ui reuses Device; public stop saves settings", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--invitation-file", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix="ba-windows-web-") as temporary:
        devices = []
        reception = None
        try:
            browser_lifetime(Path(temporary))
            if not args.invitation_file:
                spec = importlib.util.spec_from_file_location("local_reception", CORE/"tests/Reception/local_reception.py")
                local_reception = importlib.util.module_from_spec(spec); spec.loader.exec_module(local_reception)
                with socket.socket() as probe:
                    probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
                reception = local_reception.start_reception(port)
                reception_url = f"ws://127.0.0.1:{port}/reception"
            a = Device(Path(temporary)/"a"); devices.append(a)
            b = Device(Path(temporary)/"b"); devices.append(b)
            sa, sb = a.req("snapshot"), b.req("snapshot")
            assert sa["profile"] == sb["profile"] == "session_control"
            assert sa["device"] != sb["device"] and a.url != b.url
            assert not any(sa["consent"].get(k) for k in ("microphone", "speaker", "broadcast"))
            for asset in (APP / "assets").iterdir():
                original = PRODUCT/"src/Apps/WebApp/public"/asset.name
                if not original.is_file():
                    original = CORE/"src/webapp/shared"/asset.name
                if original.is_file():
                    if asset.name == "index.html":
                        # Packaging stamps the version; all other page content
                        # must still match the shared frontend source.
                        packaged = re.sub(r"Version (?:0\.\d+|SDK [0-9a-f]{8})", "Version development", asset.read_text(encoding="utf-8"))
                        assert packaged.replace(' data-tier="basic"', '', 1) == original.read_text(encoding="utf-8"), asset.name
                    else:
                        assert asset.read_bytes() == original.read_bytes(), asset.name
            print("PASS: packaged shared frontend, isolated Devices/ports, audio consent off", flush=True)
            if args.invitation_file:
                invitation = args.invitation_file.read_text().strip()
                for device in (a, b): device.req("join_session", invitation=invitation)
                for device in (a, b):
                    other = sb["device"] if device is a else sa["device"]
                    state = device.wait(lambda s: s["session"]["state"] == "authorized" and
                        any(d["id"] == other and d["state"] == "authorized" for d in s["devices"]), seconds=65)
                    print("PASS: supplied invitation, authorized peer visibility: " + json.dumps(summary(state)), flush=True)
                return
            a.req("create_session", name="Windows integration check", receptions=[reception_url])
            a.wait(lambda s: any(d.get("connected") for d in s["receptions"]["connections"].values()))
            invitation = a.req("invitation")["result"]
            b.req("join_session", invitation=invitation)
            a.wait(connected); b.wait(connected)
            print("PASS: two packaged Windows Devices see each other through local Reception", flush=True)
            a.req("send", text="Windows isolated integration check")
            b.wait(lambda s: any(m.get("text") == "Windows isolated integration check" for m in s["messages"]))
            print("PASS: authenticated chat delivered through shared runtime", flush=True)
            old_id = b.req("snapshot")["device"]
            time.sleep(.5)
            b.close()
            b = Device(b.directory); devices.append(b)
            assert b.req("snapshot")["device"] == old_id
            b.wait(connected)
            print("PASS: Device identity and joined Session survive runtime restart", flush=True)
            # Both endpoints lose their live mailboxes: the permanent link must
            # still find the creator, including a newly admitted third Device.
            a.close(); b.close()
            a = Device(a.directory); devices.append(a)
            b = Device(b.directory); devices.append(b)
            a.wait(connected, seconds=65); b.wait(connected, seconds=65)
            c = Device(Path(temporary)/"c"); devices.append(c)
            c.req("join_session", invitation=invitation)
            c.wait(lambda s: s["session"]["state"] == "authorized" and len(s["devices"]) == 3 and connected(s))
            a.wait(connected); b.wait(connected)
            print("PASS: both endpoints restart; the original invitation admits a new Device", flush=True)
            # Match Home's Join path while another Session is already active.
            slot = a.req("new_session")["session_id"]
            # The new Session takes its own ID; its tab is addressed by it from now on.
            slot = a.req("create_session", session=slot, name="Second local Session", receptions=[reception_url])["session_id"]
            link2 = a.req("invitation", session=slot)["result"]
            blank = b.req("new_session")["session_id"]
            joined = b.req("join_session", session=blank, invitation=link2)["session_id"]
            a.wait(connected, session=slot); b.wait(connected, session=joined)
            b.wait(lambda s: len(s["devices"]) == 3 and connected(s), session=b.req("list_sessions")["sessions"][0]["id"])
            again = b.req("new_session")["session_id"]
            result = b.req("join_session", session=again, invitation=link2)
            assert result["session_id"] == joined and len(result["sessions"]) == 2
            print("PASS: join into a second Session, original peers retained, repeat join deduplicated", flush=True)
        finally:
            for device in reversed(devices): device.close()
            if reception is not None:
                reception.terminate(); reception.wait(timeout=10)

if __name__ == "__main__": main()
