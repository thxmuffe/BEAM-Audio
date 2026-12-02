#!/usr/bin/env python3
"""Deploy the committed source to two Azure VMs, test them, and leave the
Azure-1 and Azure-2 Devices running in your Session. Python standard library only."""
import argparse
import hashlib
import ipaddress
import json
import os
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


# Where Azure-1 and Azure-2 keep their identity and Session between deploys.
DEVICE_HOME = "BA_CLI_HOME=/home/labadmin/.local/state/beam-audio-lab"


def load_env(path):
    """Read KEY=VALUE lines from a .env file (dotenv convention): blank lines and
    # comments are skipped, `export ` and matching quotes are dropped, and a
    variable already set in the environment wins."""
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError:
        return
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.removeprefix("export ").split("=", 1)
        key, value = key.strip(), value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        os.environ.setdefault(key, value)


def invitation(text):
    text = text.strip()
    if not text.startswith("beamaudio://") or any(c.isspace() for c in text):
        raise ValueError("BA_LAB_INVITATION must be one beamaudio:// invitation")
    return text


def ssh_ok(ssh_options, host):
    return subprocess.run(["ssh", *ssh_options, host, "true"], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--subscription", help="default: AZURE_SUBSCRIPTION from .env")
    parser.add_argument("--resource-group", help="default: AZURE_RESOURCE_GROUP from .env")
    parser.add_argument("--no-devices", action="store_true", help="test only; leave no Devices running")
    parser.add_argument("--what-if", action="store_true", help="preview only; do not create VMs")
    parser.add_argument("--ssh-from", help="controller public IPv4 /32; detected if omitted")
    args = parser.parse_args()
    # .env in the folder you run from (the OpenSound wrapper runs from its
    # checkout), then this repository's; see .env.example.
    for env in dict.fromkeys([Path.cwd() / ".env", ROOT / ".env"]):
        load_env(env)
    subscription = args.subscription or os.environ.get("AZURE_SUBSCRIPTION")
    resource_group = args.resource_group or os.environ.get("AZURE_RESOURCE_GROUP")
    if not subscription or not resource_group:
        parser.error("set AZURE_SUBSCRIPTION and AZURE_RESOURCE_GROUP in .env (see .env.example)")
    link = None
    if not args.no_devices and not args.what_if:
        if not os.environ.get("BA_LAB_INVITATION"):
            parser.error("set BA_LAB_INVITATION in .env (or use --no-devices)")
        try:
            link = invitation(os.environ["BA_LAB_INVITATION"])
        except ValueError as error:
            parser.error(str(error))
    az = shutil.which("az")
    if not az:
        parser.error("Install Azure CLI and sign in with az login")
    scope = ["--subscription", subscription, "--resource-group", resource_group]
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
    # Existing VMs keep the admin key they were created with (Azure does not
    # change it in place); this machine's key is authorized after deployment.
    template_key = Path(str(key) + ".pub")
    existing = subprocess.run([az, "vm", "show", *scope, "--name", "ba-lab-1", "--query",
                               "osProfile.linuxConfiguration.ssh.publicKeys[0].keyData", "-o", "tsv"],
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if existing.returncode == 0 and existing.stdout.strip():
        template_key = state / "vm_admin_key.pub"
        template_key.write_text(existing.stdout.strip() + "\n", encoding="utf-8")
    parameters = state / "parameters.json"
    parameters.write_text(json.dumps(render(data, "labadmin", template_key)), encoding="utf-8")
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
    for i, address in enumerate(public, 1):
        host = f"labadmin@{address}"
        if not ssh_ok(ssh_options, host):
            # Authorize this machine through the authenticated Azure control plane.
            command([az, "vm", "user", "update", *scope, "--name", f"ba-lab-{i}", "--username", "labadmin",
                     "--ssh-key-value", Path(str(key) + ".pub").read_text().strip(), "-o", "none"])
            for _ in range(12):
                if ssh_ok(ssh_options, host):
                    break
                time.sleep(5)
            else:
                raise RuntimeError(f"ba-lab-{i} does not accept this machine's SSH key")
    for i, address in enumerate(public):
        host = f"labadmin@{address}"
        command(["scp", *ssh_options, archive, host + ":source.tar"])
        command(["ssh", *ssh_options, host,
                 # Stop the Devices left running by the previous deploy before replacing their code.
                 f"for cli in /opt/beam-audio/scripts/cli/beamaudio /opt/beam-audio/scripts/cli/beam-audio; do "
                 f"if [ -x $cli ]; then {DEVICE_HOME} $cli stop device --all >/dev/null 2>&1 || true; break; fi; done; "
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
    if link:
        result["devices_running"] = []
        for i, address in enumerate(public, 1):
            name = f"Azure-{i}"
            # The invitation reaches the VM on SSH standard input; nothing stores it there.
            started = command(["ssh", *ssh_options, f"labadmin@{address}",
                               f"cd /opt/beam-audio && IFS= read -r INVITATION && exec env {DEVICE_HOME} scripts/cli/beamaudio "
                               f"new device --devicename {name} --joinsession \"$INVITATION\" --wait admitted --timeout 90s"],
                              True, input=link + "\n")
            if json.loads(started.stdout).get("state") != "ready":
                raise RuntimeError(f"{name} was not admitted to the Session")
            result["devices_running"].append(name)
            print(f"{name} is running in your Session.", flush=True)
    (state / "result.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(f"Two-host Azure test passed. Results: {state / 'result.json'}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"Azure lab failed: {exc}", file=sys.stderr)
        sys.exit(1)
