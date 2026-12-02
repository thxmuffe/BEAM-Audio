#!/usr/bin/env python3
"""Azure lab. --devices N: replace the lab's Device VMs with N new ones, Azure-1
… Azure-N, from the published Linux release; they join BA_LAB_INVITATION and
the deployment succeeds only once every one sees all the others. --tear:
delete the lab. Settings come from .env. Python standard library only."""
import argparse
import ipaddress
import json
import os
import re
import shlex
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def command(argv, capture=False, **kwargs):
    print("Running: " + " ".join(map(str, argv[:4])), flush=True)
    return subprocess.run(list(map(str, argv)), check=True, text=True,
                          stdout=subprocess.PIPE if capture else None, **kwargs)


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


# The release new Device VMs run (.github/workflows/lab-device.yml).
RELEASE_ASSET = "ba_device-linux-x86_64.tar.gz"


def release_url(name):
    """A public asset of the rolling lab-device prerelease in this repository's GitHub origin."""
    origin = command(["git", "-C", ROOT, "remote", "get-url", "origin"], True).stdout.strip()
    match = re.search(r"github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$", origin)
    if not match:
        raise RuntimeError("the origin remote is not a GitHub repository")
    return f"https://github.com/{match.group(1)}/releases/download/lab-device/{name}"


def fetch_text(url):
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            return response.read().decode().strip()
    except urllib.error.HTTPError as error:
        if error.code == 404:
            raise RuntimeError("no lab-device release yet: push to main, or run the "
                               "'Lab Device release' workflow (gh workflow run lab-device.yml)") from None
        raise


def lab_devices(az, scope):
    """The new-Device VMs' resources still in the group (VMs, disks, interfaces, IPs)."""
    return json.loads(command([az, "resource", "list", *scope[:2], "--resource-group", scope[3], "--query",
                               "[?starts_with(name, 'ba-dev-')].id", "-o", "json"], True).stdout)


def new_devices(az, scope, count, link, data, key, state, what_if):
    """Replace the Device VMs with `count` new ones; 0 removes them."""
    every = json.loads(command([az, "vm", "list", *scope, "--query",
                                "[].{id:id,name:name,tag:tags.\"ba-lab\"}", "-o", "json"], True).stdout)
    vms = [vm["id"] for vm in every if vm["tag"] == "new-device"]
    others = sorted(vm["name"] for vm in every if vm["tag"] != "new-device")
    if others and count:
        # The retired two-host lab's VMs run Devices named Azure-1 and Azure-2,
        # which the new Devices would take for each other.
        problem = (f"other VMs in the lab group ({', '.join(others)}) may run Devices with the "
                   "same names: remove them first with --tear")
        if not what_if:
            raise RuntimeError(problem)
        print(f"A real run stops here: {problem}.", flush=True)
    if what_if:
        print(f"Would remove {len(vms)} and create {count} new Device VMs.")
    elif vms:
        # Every Device it makes is new: no VM carries over an identity or Session.
        print(f"Removing the {len(vms)} previous Device VMs, so every Device is new.", flush=True)
        command([az, "vm", "delete", "--ids", *vms, "--yes", "--no-wait"])
    if not what_if:
        # Their disks, interfaces and IPs go after them; new VMs reuse the names.
        deadline = time.monotonic() + 1200
        while lab_devices(az, scope):
            if time.monotonic() > deadline:
                raise RuntimeError("the previous Device VMs were not deleted in 20 minutes")
            time.sleep(10)
    if count == 0:
        return
    try:
        built = fetch_text(release_url("commit.txt"))
        digest = fetch_text(release_url(RELEASE_ASSET + ".sha256")).split()[0]
    except RuntimeError as error:
        if not what_if:
            raise
        print(f"Preview without a release ({error}).", flush=True)
        built, digest = "none", "0" * 64
    head = command(["git", "-C", ROOT, "rev-parse", "HEAD"], True).stdout.strip()
    print(f"Release built from commit {built[:12]}.", flush=True)
    if built != head:
        print(f"Your checkout is at {head[:12]}: push it and let the Lab Device release workflow "
              "finish to run newer code.", flush=True)
    script = (HERE / "azure" / "device-init.sh").read_text(encoding="utf-8")
    for name, value in (("RELEASE_URL", release_url(RELEASE_ASSET)), ("RELEASE_SHA256", digest),
                        ("INVITATION", link or ""), ("COUNT", str(count))):
        script = script.replace(f"@{name}@", shlex.quote(value))
    net = data["network"]
    values = dict(networkCidr=net["cidr"], subnetCidr=net["subnet"], sshFrom=net["ssh_from"], count=count,
                  vmSize=data["devices_vm_size"], adminUser="labadmin",
                  sshPublicKey=Path(str(key) + ".pub").read_text(encoding="utf-8").strip(), setupScript=script)
    # The invitation is in setupScript: an owner-only file, removed after the deployment.
    parameters = state / "devices-parameters.json"
    parameters.touch(mode=0o600)
    parameters.write_text(json.dumps({"$schema": "https://schema.management.azure.com/schemas/2019-04-01/"
                                      "deploymentParameters.json#", "contentVersion": "1.0.0.0",
                                      "parameters": {k: {"value": v} for k, v in values.items()}}), encoding="utf-8")
    try:
        options = [*scope, "--name", "ba-lab-devices", "--mode", "Incremental",
                   "--template-file", HERE / "azure" / "devices.bicep", "--parameters", "@" + str(parameters)]
        if what_if:
            command([az, "deployment", "group", "what-if", *options])
            return
        names = ", ".join(f"Azure-{i}" for i in range(1, count + 1)) if count <= 4 else f"Azure-1 … Azure-{count}"
        print(f"Creating {names}. Each VM finishes only when its Device is in the Session and sees "
              f"the other {count - 1}; that takes a few minutes.", flush=True)
        # Each VM's setup script reports its own failure (who it could not see).
        command([az, "deployment", "group", "create", *options, "-o", "none"])
    finally:
        parameters.unlink(missing_ok=True)
    print(f"Connected: {names} are in your Session and all see each other. "
          "Remove them with --devices 0 or --tear.", flush=True)


def tear(az, scope, resource_group, yes):
    """Delete every resource in the dedicated lab group; the group itself stays."""
    resources = json.loads(command([az, "resource", "list", *scope[:2], "--resource-group", resource_group,
                                    "--query", "[].{name:name,type:type}", "-o", "json"], True).stdout)
    if not resources:
        print(f"{resource_group} is already empty.")
        return
    for r in sorted(resources, key=lambda r: (r["type"], r["name"])):
        print(f"  {r['type'].split('/', 1)[1]}: {r['name']}")
    if not yes:
        if not sys.stdin.isatty():
            raise RuntimeError("--tear deletes everything listed above; add --yes to confirm without a prompt")
        answer = input(f"Delete these {len(resources)} resources? Type the group name ({resource_group}) to confirm: ")
        if answer.strip() != resource_group:
            print("Nothing deleted.")
            return
    # A Complete deployment of an empty template removes everything in the group.
    with tempfile.TemporaryDirectory(prefix="ba-lab-tear-") as directory:
        empty = Path(directory) / "empty.json"
        empty.write_text(json.dumps({"$schema": "https://schema.management.azure.com/schemas/2019-04-01/"
                                     "deploymentTemplate.json#", "contentVersion": "1.0.0.0", "resources": []}),
                         encoding="utf-8")
        command([az, "deployment", "group", "create", *scope, "--name", "ba-lab-tear", "--mode", "Complete",
                 "--template-file", empty, "-o", "none"])
    print(f"Deleted the lab in {resource_group}; the resource group itself remains.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--subscription", help="default: AZURE_SUBSCRIPTION from .env")
    parser.add_argument("--resource-group", help="default: AZURE_RESOURCE_GROUP from .env")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--devices", type=int, metavar="N",
                      help="replace the Device VMs with N new Devices, Azure-1 … Azure-N, that join "
                           "BA_LAB_INVITATION and must all see each other (0 removes them)")
    mode.add_argument("--tear", action="store_true", help="delete everything in the lab resource group")
    parser.add_argument("--yes", action="store_true", help="with --tear: do not ask for confirmation")
    parser.add_argument("--what-if", action="store_true", help="preview only; change nothing")
    parser.add_argument("--ssh-from", help="controller public IPv4 /32; detected if omitted")
    args = parser.parse_args()
    if args.devices is not None and args.devices < 0:
        parser.error("--devices takes 0 or more")
    # .env in the folder you run from (the OpenSound wrapper runs from its
    # checkout), then this repository's; see .env.example.
    for env in dict.fromkeys([Path.cwd() / ".env", ROOT / ".env"]):
        load_env(env)
    subscription = args.subscription or os.environ.get("AZURE_SUBSCRIPTION")
    resource_group = args.resource_group or os.environ.get("AZURE_RESOURCE_GROUP")
    if not subscription or not resource_group:
        parser.error("set AZURE_SUBSCRIPTION and AZURE_RESOURCE_GROUP in .env (see .env.example)")
    link = None
    if args.devices:
        if not os.environ.get("BA_LAB_INVITATION"):
            parser.error("set BA_LAB_INVITATION in .env (see .env.example)")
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
    if args.tear:
        if args.what_if:
            command([az, "resource", "list", *scope[:2], "--resource-group", resource_group, "-o", "table"])
            return
        tear(az, scope, resource_group, args.yes)
        return
    key = state / "id_rsa"
    if not key.exists():
        command(["ssh-keygen", "-q", "-t", "rsa", "-b", "3072", "-N", "", "-f", key])
    data = json.loads((HERE / "lab.json").read_text(encoding="utf-8"))
    if not ipaddress.IPv4Network(data["network"]["subnet"]).subnet_of(ipaddress.IPv4Network(data["network"]["cidr"])):
        raise ValueError("lab.json: the subnet must be inside the network")
    source = args.ssh_from
    if not source:
        with urllib.request.urlopen("https://api.ipify.org", timeout=20) as response:
            source = response.read().decode().strip() + "/32"
    network = ipaddress.IPv4Network(source)
    if network.prefixlen != 32 or not network.network_address.is_global:
        parser.error("--ssh-from must be the controller's public IPv4 /32")
    data["network"]["ssh_from"] = str(network)
    if subprocess.run([az, "bicep", "version"], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode:
        command([az, "bicep", "install"])
    new_devices(az, scope, args.devices, link, data, key, state, args.what_if)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"Azure lab failed: {exc}", file=sys.stderr)
        sys.exit(1)
