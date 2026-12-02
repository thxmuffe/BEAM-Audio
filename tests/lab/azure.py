#!/usr/bin/env python3
"""Create, prepare and test two Azure VMs; Python standard library only."""
import argparse
import hashlib
import ipaddress
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request

from lab import HERE, ROOT, config, render


def command(argv, capture=False, **kwargs):
    print("Running: " + " ".join(map(str, argv[:4])), flush=True)
    return subprocess.run(list(map(str, argv)), check=True, text=True,
                          stdout=subprocess.PIPE if capture else None, **kwargs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--subscription", required=True)
    parser.add_argument("--resource-group", required=True)
    parser.add_argument("--what-if", action="store_true", help="preview only; do not create VMs")
    parser.add_argument("--ssh-from", help="controller public IPv4 /32; detected if omitted")
    args = parser.parse_args()
    az = shutil.which("az")
    if not az:
        parser.error("Install Azure CLI and sign in with az login")
    scope = ["--subscription", args.subscription, "--resource-group", args.resource_group]
    group = json.loads(command([az, "group", "show", *scope, "-o", "json"], True).stdout)
    state = ROOT / "builds" / "azure-lab" / group["id"].split("/")[2] / group["name"]
    state.mkdir(parents=True, exist_ok=True)
    key = state / "id_rsa"
    if not key.exists():
        command(["ssh-keygen", "-q", "-t", "rsa", "-b", "3072", "-N", "", "-f", key])
    data = config(HERE / "lab.json")
    source = args.ssh_from
    if not source:
        with urllib.request.urlopen("https://api.ipify.org", timeout=20) as response:
            source = response.read().decode().strip() + "/32"
    network = ipaddress.IPv4Network(source)
    if network.prefixlen != 32 or not network.network_address.is_global:
        parser.error("--ssh-from must be the controller's public IPv4 /32")
    data["network"]["ssh_from"] = str(network)
    parameters = state / "parameters.json"
    parameters.write_text(json.dumps(render(data, "labadmin", Path(str(key) + ".pub"))), encoding="utf-8")
    template = HERE / "azure" / "main.bicep"
    if subprocess.run([az, "bicep", "version"], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode:
        command([az, "bicep", "install"])
    base = [az, "deployment", "group"]
    options = [*scope, "--name", "ba-lab", "--mode", "Incremental", "--template-file", template,
               "--parameters", "@" + str(parameters)]
    command([*base, "what-if", *options])
    if args.what_if:
        return
    deployment = json.loads(command([*base, "create", *options, "-o", "json"], True).stdout)
    public = deployment["properties"]["outputs"]["publicIPs"]["value"]
    known = state / "known_hosts"
    lines = []
    # Trust SSH keys obtained through the authenticated Azure control plane.
    for i, address in enumerate(public, 1):
        result = json.loads(command([az, "vm", "run-command", "invoke", *scope,
            "--name", f"ba-lab-{i}", "--command-id", "RunShellScript", "--scripts",
            "cat /etc/ssh/ssh_host_ed25519_key.pub", "-o", "json"], True).stdout)
        output = "\n".join(item["message"] for item in result["value"])
        hostkey = next(line for line in output.splitlines() if line.startswith("ssh-ed25519 "))
        lines.append(address + " " + " ".join(hostkey.split()[:2]))
    known.write_text("\n".join(lines) + "\n", encoding="utf-8")
    ssh_options = ["-i", str(key), "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
                   "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={known}"]
    archive = state / "source.tar"
    # Deploy a reproducible committed source tree plus this lab's current scripts.
    revision = command(["git", "-C", ROOT, "rev-parse", "HEAD"], True).stdout.strip()
    command(["git", "-C", ROOT, "archive", "--format=tar", "--output", archive, revision])
    with tarfile.open(archive, "a") as bundle:
        helper = ROOT / "tests" / "control" / "session_device.py"
        bundle.add(helper, arcname=helper.relative_to(ROOT).as_posix())
        for path in HERE.rglob("*"):
            if path.is_file() and "__pycache__" not in path.parts:
                bundle.add(path, arcname=path.relative_to(ROOT).as_posix())
    for i, address in enumerate(public):
        host = f"labadmin@{address}"
        command(["scp", *ssh_options, archive, host + ":source.tar"])
        command(["ssh", *ssh_options, host,
                 "mkdir -p /opt/beam-audio 2>/dev/null || sudo install -d -o labadmin -g labadmin /opt/beam-audio; "
                 "tar -xf ~/source.tar -C /opt/beam-audio && "
                 "bash /opt/beam-audio/tests/lab/azure/setup.sh"])
        data["hosts"][i]["ssh"] = address
    data["ssh_options"] = ssh_options
    runtime = state / "lab.json"
    runtime.write_text(json.dumps(data, indent=2), encoding="utf-8")
    command([sys.executable, HERE / "lab.py", "--config", runtime, "run"])
    result = {"source_revision": revision, "source_bundle_sha256": hashlib.sha256(archive.read_bytes()).hexdigest(), "public_ips": public,
              "private_ips": [h["ip"] for h in data["hosts"]], "devices": sum(h["devices"] for h in data["hosts"]),
              "reception_url": data["session"]["reception_url"],
              "direct_udp_and_chat": "passed", "checked_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    (state / "result.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(f"Two-host Azure test passed. Results: {state / 'result.json'}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"Azure lab failed: {exc}", file=sys.stderr)
        sys.exit(1)
