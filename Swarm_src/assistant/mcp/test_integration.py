"""One real stdio client, two private CLI Devices and a loopback Reception."""
import asyncio
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from mcp import Client, StdioServerParameters

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Swarm_tests/Reception"))
import local_reception


async def check(env, url):
    def cli(*args):
        return subprocess.check_output([ROOT / "scripts/cli/beamaudio", *args], env=env,
                                       cwd=ROOT, timeout=35, text=True).strip()

    def owner(name, method, **args):
        return json.loads(cli("call", "device", "--devicename", name, "--request",
                              json.dumps(dict(method=method, **args))))

    cli("new", "device", "--devicename", "Host", "--createsession", "--reception", url)
    invitation = cli("get", "invitation", "--devicename", "Host")
    cli("new", "device", "--devicename", "Peer", "--joinsession", invitation, "--reception", url)
    cli("wait", "device", "--devicename", "Host,Peer", "--until", "ready", "--timeout", "20s")
    ids = {n: owner(n, "snapshot")["device"] for n in ("Host", "Peer")}
    params = StdioServerParameters(command=str(ROOT / "aliases/avoin-mcp"),
                                   args=["--devicename", "Host"], env={"BA_CLI_HOME": env["BA_CLI_HOME"]})
    async with Client(params) as client:
        assert f"BEAM Audio {client.server_info.version}" == cli("--version")
        async def tool(name, **args):
            response = await client.call_tool(name, args)
            assert not response.is_error, response.content
            assert invitation not in str(response)
            return response.structured_content

        assert {t.name for t in (await client.list_tools()).tools} == {
            "list_sessions", "list_devices", "describe_messages", "send_request", "get_reply", "session_report", "send_message"}
        docs = await client.read_resource("avoin://docs/messages")
        assert "waiting_for_approval" in docs.contents[0].text
        [session] = (await tool("list_sessions"))["sessions"]
        scope = session["id"]
        devices = (await tool("list_devices", session=scope))["devices"]
        assert {d["id"]: d["local"] for d in devices} == {ids["Host"]: True, ids["Peer"]: False}, devices
        invalid = await client.call_tool("send_request", dict(session=scope, device=ids["Host"], read="policy"))
        assert invalid.is_error

        async def inspect(device, read):
            sent = await tool("send_request", session=scope, device=device, read=read)
            key = sent["request_id"]
            reply = await tool("get_reply", request_id=key)
            assert (await tool("get_reply", request_id=key))["status"] == "unknown_request"
            return reply

        found = (await tool("session_report", session=scope, minutes=5))["result"]
        assert {d["id"] for d in found["devices"]} == set(ids.values()) and not found["not_answered"], found
        assert all(d["levels"] and d["join"] and d["now"]["neighbours"] == 1 for d in found["devices"]), found
        assert (await tool("session_report", session="0" * 32))["status"] == "no_session"
        owner("Peer", "auto_accept", enabled=False)
        owner("Peer", "policy", key="inspect", value="no")
        found = (await tool("session_report", session=scope, device=ids["Peer"]))["result"]
        assert [r["error"] for r in found["not_answered"]] == ["refused"] and not found["devices"], found
        print("PASS session_report reads both Devices and obeys Inspect")

        assert await tool("send_message", session=scope, text="testing a theory") == {"status": "sent"}
        for _ in range(20):
            texts = [m["text"] for m in owner("Peer", "snapshot")["messages"]]
            if "AI: testing a theory" in texts:
                break
            await asyncio.sleep(0.5)
        assert "AI: testing a theory" in texts, texts
        assert (await tool("send_message", session=scope, text="/ai hello"))["status"] != "sent"
        print("PASS send_message reaches the other Device, and /ai is refused")

        for name, device in ids.items():
            owner(name, "auto_accept", enabled=False)
            owner(name, "policy", key="inspect", value="no")
            denied = await inspect(device, "state")
            assert denied == {"status": "refused"}, denied
            owner(name, "policy", key="inspect", value="ask")
            pending = await inspect(device, "capabilities")
            assert pending == {"status": "waiting_for_approval"}, pending
            requests = owner(name, "snapshot")["configuration"]["requests"]
            assert {"key": "inspect", "from": "local" if name == "Host" else ids["Host"]} in requests
            owner(name, "answer_consent", key="inspect", allow=True)
            state = await inspect(device, "state")
            assert state["status"] == "ok" and state["result"]["session"]["state"] == "authorized", state
            assert set(state["result"]) == {"observed_at_ms", "session", "clock", "response_time", "audio"}
            caps = await inspect(device, "capabilities")
            assert caps["status"] == "ok" and "speaker" in caps["result"]["audio"], caps
            owner(name, "policy", key="inspect", value="no")
            assert await inspect(device, "capabilities") == {"status": "refused"}
            print(f"PASS {name} refused, asked, allowed both reads and revoked")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="avoin-mcp-") as home:
        env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS="", ERL_AFLAGS="-ba_device clock_reference system")
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        reception = local_reception.start_reception(port)
        try:
            asyncio.run(check(env, f"ws://127.0.0.1:{port}/reception"))
        finally:
            subprocess.run([ROOT / "scripts/cli/beamaudio", "stop", "device", "--all", "--yes"],
                           cwd=ROOT, env=env, capture_output=True, timeout=40, check=True)
            reception.terminate()
            reception.wait(timeout=10)
