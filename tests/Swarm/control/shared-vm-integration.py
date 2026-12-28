"""Silent Devices use real Reception, ICE and gossip in one local VM."""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session


def main():
    with cli_session("shared", beamvm="shared") as cli:
        for name in ("creator", "peer"):
            directory = cli.devices / name
            directory.mkdir()
            (directory / "user.device.config").write_text("{automation,#{choices => #{inspect => always}}}.\n")
        cli.create("creator")
        cli.join("peer")
        a, b = [cli.api(name, "snapshot") for name in ("creator", "peer")]
        assert a["device"] != b["device"]
        assert a["managed"]["os_pid"] == b["managed"]["os_pid"]
        ids = {a["device"], b["device"]}

        def both(name):
            cli.wait("both peers answer", 15, lambda: {row["id"] for row in cli.call(
                name, "session_devices", die_off_ms=300, t_max_ms=1500)}, lambda seen: seen == ids)

        def history(name, target):
            reply = cli.run("call", "device", "--devicename", name,
                            request=dict(method="inspect", device=target, joins_before=1000000))
            return reply["result"]["history_id"]

        both("creator")
        both("peer")
        remote = history("creator", b["device"])
        assert remote == history("peer", b["device"])
        assert remote != history("creator", a["device"])
        cli.call("peer", "leave_session")
        cli.until("peer", lambda s: s["session"]["state"] == "idle")
        cli.call("peer", "join_session", invitation=cli.invitation)
        both("creator")
        assert remote == history("creator", b["device"])
        cli.run("stop", "device", "--devicename", "peer")
        assert cli.api("creator", "snapshot")["device"] == a["device"]
        cli.join("peer")
        both("peer")
        cli.run("kill", "device", "--devicename", "peer")
        assert cli.api("creator", "snapshot")["managed"]["os_pid"] == a["managed"]["os_pid"]
        print("PASS shared VM join, bidirectional requests, leave, rejoin and restart")


if __name__ == "__main__":
    main()
