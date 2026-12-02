#!/usr/bin/env python3
"""Render Azure parameters or exercise real headless Devices over private UDP."""
import argparse
import asyncio
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile

import yaml

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CONTROL = HERE.parent / "control"
sys.path.insert(0, str(CONTROL))
from session_device import Device, VM_FLAGS


def config(path):
    data = yaml.safe_load(path.read_text())
    net = data["network"]
    vnet, subnet, access = (ipaddress.IPv4Network(net[key])
                            for key in ("cidr", "subnet", "ssh_from"))
    if not subnet.subnet_of(vnet):
        raise ValueError("the lab subnet must be inside the virtual network")
    if access.prefixlen == 0:
        raise ValueError("configure an approved private SSH source, not 0.0.0.0/0")
    hosts = data["hosts"]
    if len(hosts) < 2:
        raise ValueError("use at least two hosts")
    seen = set()
    for host in hosts:
        ip = ipaddress.IPv4Address(host["ip"])
        # Azure reserves the first four and last addresses of each subnet.
        if ip not in subnet or not 4 <= int(ip) - int(subnet.network_address) < subnet.num_addresses - 1 or ip in seen:
            raise ValueError(f"{ip} is not a unique usable Azure address in {subnet}")
        seen.add(ip)
        if type(host["devices"]) is not int or host["devices"] < 1:
            raise ValueError("each host needs a positive integer Device count")
    port, timeout = (data["session"][k] for k in ("reception_port", "timeout_s"))
    if type(port) is not int or not 1024 <= port <= 65535:
        raise ValueError("Reception port must be 1024–65535")
    if type(timeout) is not int or not 1 <= timeout <= 600:
        raise ValueError("timeout_s must be 1–600")
    return data


def render(data, user, public_key_path):
    if not re.fullmatch(r"[a-z][a-z0-9_-]{0,30}", user) or user in {"root", "admin", "administrator"}:
        raise ValueError("invalid Azure Linux admin user")
    key = public_key_path.read_text().strip()
    if not re.fullmatch(r"(?:ssh-ed25519|ssh-rsa) [A-Za-z0-9+/]+={0,2}(?: [^\r\n]*)?", key):
        raise ValueError("supply an SSH public key file")
    net = data["network"]
    values = dict(networkCidr=net["cidr"], subnetCidr=net["subnet"], sshFrom=net["ssh_from"],
                  hosts=[{"ip": h["ip"]} for h in data["hosts"]],
                  receptionPort=data["session"]["reception_port"], vmSize=data["azure"]["vm_size"],
                  adminUser=user, sshPublicKey=key)
    return {"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
            "contentVersion": "1.0.0.0", "parameters": {k: {"value": v} for k, v in values.items()}}


def preview(data, args):
    az = shutil.which("az")
    if not az:
        raise RuntimeError("Azure CLI (az) was not found on PATH")
    with tempfile.TemporaryDirectory(prefix="ba-azure-preview-") as directory:
        path = Path(directory)
        key = args.ssh_public_key
        if key is None:
            # Preview only: no guest is created and neither key is retained.
            ssh_keygen = shutil.which("ssh-keygen")
            if not ssh_keygen:
                raise RuntimeError("install OpenSSH or pass --ssh-public-key FILE")
            private = path / "preview"
            subprocess.run([ssh_keygen, "-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", str(private)],
                           check=True)
            key = path / "preview.pub"
        parameters = path / "parameters.json"
        parameters.write_text(json.dumps(render(data, args.user, key)), encoding="utf-8")
        return subprocess.call([az, "deployment", "group", "what-if",
                                "--subscription", args.subscription, "--resource-group", args.resource_group,
                                "--mode", "Incremental", "--template-file", str(HERE / "azure" / "main.bicep"),
                                "--parameters", f"@{parameters}"])


def serve(ip):
    # Test-only stdio endpoint: no remotely listening management socket.
    paths = sorted((ROOT / "builds/intermediates/control/default/lib").glob("*/ebin"))
    if not any((path / "ba_session.beam").is_file() for path in paths):
        raise RuntimeError("Compile BEAM Audio first: rebar3 compile")
    with tempfile.TemporaryDirectory(prefix="ba-lab-device-") as directory:
        state = Path(directory)
        subprocess.run(["erlc", "-Werror", "-o", directory, str(CONTROL / "ba_session_probe.erl")], check=True)
        (state / "settings.config").write_text("{runtime,#{direct_stun_urls => []}}.\n")
        env = {k: v for k, v in os.environ.items() if not k.startswith("BA_TEST_")}
        env.update(BA_LOCAL_IP=str(ip), BA_STATE_DIR=directory, BA_IDENTITY_SEED=secrets.token_hex(32).upper())
        return subprocess.call(["erl", *VM_FLAGS, "-noshell", "-pa", directory, *map(str, paths),
                                "-s", "ba_session_probe", "main"], env=env)


async def run(data, user, remote_root, local):
    count = sum(h["devices"] for h in data["hosts"])
    if count > 16:
        raise ValueError("the initial lab runner is capped at 16 Devices pending per-host capacity checks")
    timeout = data["session"]["timeout_s"]
    devices = []
    url = f'ws://{("127.0.0.1" if local else data["hosts"][0]["ip"])}:{data["session"]["reception_port"]}/reception'
    try:
        async with asyncio.timeout(timeout):
            for host in data["hosts"]:
                ip = host["ip"]
                if local:
                    command = [sys.executable, str(HERE / "lab.py"), "serve", "127.0.0.1"]
                else:
                    entrypoint = shlex.join(["python3", f"{remote_root}/tests/lab/lab.py", "serve", ip])
                    command = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                               "-o", "ConnectTimeout=10", "-T", f"{user}@{ip}", entrypoint]
                for _ in range(host["devices"]):
                    process = await asyncio.create_subprocess_exec(*command, stdin=asyncio.subprocess.PIPE,
                                                                   stdout=asyncio.subprocess.PIPE)
                    devices.append(Device(process))
            for device, hello in zip(devices, await asyncio.gather(*(d.read() for d in devices))):
                device.id = hello["id"]
            if len({d.id for d in devices}) != count:
                raise RuntimeError("A Device identity was reused")
            creator, *peers = devices
            if not (await creator.ask("create", receptions=[url])).get("ok"):
                raise RuntimeError("Session create was not accepted")
            invitation = (await creator.ask("invite"))["value"]
            replies = await asyncio.gather(*(peer.ask("join", invitation=invitation, reception=url) for peer in peers))
            if not all(reply.get("ok") for reply in replies):
                raise RuntimeError("A Device did not accept the invitation")
            print(f"{count}/{count} Devices accepted the Session", flush=True)

            # A signed exchange can use Reception; insist on a connected direct
            # graph independently, in both directions for the two-Device case.
            while True:
                rows = await asyncio.gather(*(d.ask("load_udp_neighbours") for d in devices))
                graph = {d.id: set(row.get("neighbours", [])) for d, row in zip(devices, rows)}
                if all(reaches_all(graph, start.id) for start in (creator, peers[-1])):
                    break
                await asyncio.sleep(.2)
            print("Direct UDP routes ready from both test publishers", flush=True)

            for sender in (creator, peers[-1]):
                message = "lab:" + secrets.token_hex(8)
                waiting = [d for d in devices if d is not sender]
                if not (await sender.ask("load_chat_send", text=message)).get("ok"):
                    raise RuntimeError("Chat send was not accepted")
                while waiting:
                    histories = await asyncio.gather(*(d.ask("chat_history") for d in waiting))
                    waiting = [d for d, lines in zip(waiting, histories)
                               if not any(line["sender"] == sender.id and line["text"] == message for line in lines)]
                    if waiting:
                        await asyncio.sleep(.2)
            print(json.dumps({"profile": "local-loopback" if local else "private-hosts", "devices": count,
                              "direct_udp_routes": True, "chat_received_per_publisher": count - 1}))
    finally:
        for device in devices:
            device.process.stdin.close()
        try:
            await asyncio.wait_for(asyncio.gather(*(d.process.wait() for d in devices)), timeout=5)
        except TimeoutError:
            for d in devices:
                if d.process.returncode is None:
                    try:
                        d.process.kill()
                    except ProcessLookupError:
                        pass
            await asyncio.gather(*(d.process.wait() for d in devices))


def reaches_all(graph, start):
    reached, pending = {start}, [start]
    for node in pending:
        for peer in (graph[node] & graph.keys()) - reached:
            reached.add(peer)
            pending.append(peer)
    return reached == graph.keys()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=HERE / "lab.yaml")
    commands = parser.add_subparsers(dest="action", required=True)
    spec = commands.add_parser("render")
    spec.add_argument("--user", required=True)
    spec.add_argument("--ssh-public-key", type=Path, required=True)
    what_if = commands.add_parser("what-if", help="preview the Azure lab without deploying")
    what_if.add_argument("--subscription", required=True)
    what_if.add_argument("--resource-group", required=True)
    what_if.add_argument("--user", default="labadmin")
    what_if.add_argument("--ssh-public-key", type=Path)
    controller = commands.add_parser("run")
    controller.add_argument("--user", default="labadmin")
    controller.add_argument("--remote-root", default="/opt/beam-audio")
    controller.add_argument("--local", action="store_true", help="loopback self-check, not a cross-host test")
    device = commands.add_parser("serve")
    device.add_argument("ip", type=ipaddress.IPv4Address)
    args = parser.parse_args()
    try:
        if args.action == "serve":
            return serve(args.ip)
        data = config(args.config)
        if args.action == "what-if":
            return preview(data, args)
        if args.action == "render":
            print(json.dumps(render(data, args.user, args.ssh_public_key), indent=2))
        else:
            if not re.fullmatch(r"[a-z][a-z0-9_-]{0,30}", args.user):
                raise ValueError("invalid SSH user")
            asyncio.run(run(data, args.user, args.remote_root, args.local))
        return 0
    except (ValueError, KeyError, TypeError, OSError, RuntimeError, subprocess.CalledProcessError, yaml.YAMLError) as exc:
        print(f"Lab failed: {exc or type(exc).__name__}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
