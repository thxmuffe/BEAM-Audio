#!/usr/bin/env python3
"""Azure lab. --devices N: set the number of the lab's Devices to N (Azure-1 …
Azure-N), several to a VM until a VM's memory is 65 % used (--one-per-vm: one small VM
each), from the published Linux release. They join the invitation in
src/base/configuration/device.config, and the deployment succeeds
only once every one has direct paths to other Devices. --update deploys the latest release
to the existing VMs without replacing identities or state. --list lists each Device's web app
address. --tear deletes the lab. The Azure account settings come from .env.
Python standard library only."""
import argparse
import base64
import concurrent.futures
import gzip
import ipaddress
import json
import os
import re
import shlex
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

import lab_placement

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


VERBOSE = False


def command(argv, capture=False, **kwargs):
    """Show lab progress by default and subprocess names only on request."""
    words = list(map(str, argv))
    label = Path(words[0]).name
    if label in ("az", "az.cmd", "az.exe"):
        label = " ".join([label] + [arg for arg in words[1:4] if not arg.startswith("-") and arg.isalpha()])
    if VERBOSE:
        print(f"  {label}", file=sys.stderr, flush=True)
    result = subprocess.run(words, text=True, stdout=subprocess.PIPE if capture else None,
                            stderr=None if VERBOSE else subprocess.PIPE, **kwargs)
    if result.returncode:
        detail = (result.stderr or "").strip()
        if "SkuNotAvailable" in detail:
            match = re.search(r"Capacity Restrictions: ([^']+)' .*?location '([^']+)'", detail)
            if match:
                size, location = match.groups()
                raise RuntimeError(f"{size} is unavailable in {location}. Try another VM size or region.")
        raise RuntimeError(detail or f"{label} exited with code {result.returncode}")
    if result.stderr:
        print(result.stderr.rstrip(), file=sys.stderr)
    return result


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


MASTER = ROOT / "src" / "device" / "configuration" / "device.config"


def device_settings():
    """The master settings every lab Device gets; they must hold a saved Session to join."""
    text = MASTER.read_text(encoding="utf-8")
    if not re.search(r'link\s*=>\s*<<"beamaudio://[^"\s]+">>', text):
        raise ValueError(f"{MASTER} has no saved Session link to join")
    return text


# The release new Device VMs run (.github/workflows/lab-device.yml).
RELEASE_ASSET = "ba_device-linux-x86_64.tar.gz"
NAME = "Azure"  # the Devices are NAME-1 … NAME-N: the region (Azure for --resource-group)
DEFAULT_REGION = "swedencentral"
MAX_PER_VM = 15  # Devices per host VM unless --max-per-vm says otherwise

# A verb word is its switch, as in beamaudio: `deploy azure status` = `deploy azure --status`.
VERBS = {"status": "--status", "list": "--list", "update": "--update", "tear": "--tear", "devices": "--devices", "add": "--add",
         "region": "--region", "help": "--help"}
VALUE_SWITCHES = {"--subscription", "--resource-group", "--web-assets", "--ssh-from"}


def verbs(argv):
    """The arguments with verb words turned into their switches (not a word that is a switch's value)."""
    return [VERBS.get(arg, arg) if i == 0 or argv[i - 1] not in VALUE_SWITCHES else arg
            for i, arg in enumerate(argv)]


def list_regions(az, subscription, one_per_vm):
    config = json.loads((HERE / "lab.json").read_text(encoding="utf-8"))
    size = config["devices_vm_size" if one_per_vm else "host_vm_size"]
    result = command([az, "vm", "list-skus", "--subscription", subscription,
                      "--resource-type", "virtualMachines", "--size", size,
                      "--query", f"[?name=='{size}'].locations[]", "-o", "json"], True)
    print(f"Azure SKU listings for {size} on {subscription}. Policy, quota and capacity may still prevent deployment.")
    for region in sorted({name.lower() for name in json.loads(result.stdout)}):
        print(region)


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


def lab_vms(az, scope):
    """The Device VMs with their public IPs, in number order."""
    found = json.loads(command([az, "vm", "list", "-d", *scope, "--query",
                                "[?tags.\"ba-lab\"=='new-device'].{name:name,ip:publicIps}", "-o", "json"], True).stdout)
    return sorted(found, key=lambda vm: int(vm["name"].rsplit("-", 1)[1]))


def ssh_options(key, known):
    return ["-i", str(key), "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
            "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={known}"]


def trust_hosts(az, scope, vms, state):
    """Write known_hosts from the SSH host keys each VM reported through Azure
    (its setup output), not from the network."""
    lines = []
    for vm in vms:
        output = command([az, "vm", "extension", "show", *scope, "--vm-name", vm["name"], "--name", "lab-device",
                          "--instance-view", "--query", "instanceView.statuses[0].message", "-o", "tsv"], True).stdout
        found = re.search(r"HOSTKEY (ssh-ed25519 [A-Za-z0-9+/=]+)", output)
        if not found:
            # The setup script did not finish (its output has no key): ask the VM
            # through Azure instead, still not over the network.
            result = json.loads(command([az, "vm", "run-command", "invoke", *scope, "--name", vm["name"],
                "--command-id", "RunShellScript", "--scripts",
                "echo HOSTKEY $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)", "-o", "json"], True).stdout)
            output = "\n".join(item.get("message", "") for item in result.get("value", []))
            found = re.search(r"HOSTKEY (ssh-ed25519 [A-Za-z0-9+/=]+)", output)
        if not found:
            raise RuntimeError(f"{vm['name']} did not report its SSH host key")
        lines.append(f"{vm['ip']} {found.group(1)}")
    known = state / "known_hosts"
    known.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return known


def upload_web(az, scope, vms, key, state, assets):
    """Copy the front end to every Device VM; its web app serves it from disk."""
    if not (assets / "index.html").is_file():
        raise RuntimeError(f"{assets} has no index.html: build the front end first")
    known = trust_hosts(az, scope, vms, state)
    options = ssh_options(key, known)
    archive = state / "webapp.tgz"
    with tarfile.open(archive, "w:gz") as bundle:
        for path in sorted(assets.iterdir()):
            if path.is_file():
                bundle.add(path, arcname=path.name)

    def one(vm):
        host = f"labadmin@{vm['ip']}"
        subprocess.run(["scp", *options, str(archive), f"{host}:/tmp/webapp.tgz"], check=True)
        subprocess.run(["ssh", *options, host,
                        "sudo rm -rf /var/lib/ba-device/webapp/* && "
                        "sudo tar -xzf /tmp/webapp.tgz -C /var/lib/ba-device/webapp --no-same-owner && "
                        "sudo chown -R ba-device:ba-device /var/lib/ba-device/webapp && rm /tmp/webapp.tgz"],
                       check=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(one, vms))
    print(f"Front end copied to {len(vms)} Devices.", flush=True)


def host_vms(az, scope):
    """The VMs that run several Devices, with the Device numbers each was last given
    (its tag), in VM number order."""
    found = json.loads(command([az, "vm", "list", "-d", *scope, "--query",
        "[?tags.\"ba-lab\"=='device-host'].{name:name,ip:publicIps,numbers:tags.\"ba-lab-devices\"}",
        "-o", "json"], True).stdout)
    return sorted(found, key=lambda vm: device_number(vm["name"]))


def entry_points(az, scope):
    """Each Device's web app address line, by Device number."""
    lines = {}
    for vm in lab_vms(az, scope):
        lines[device_number(vm["name"])] = f"{NAME}-{device_number(vm['name'])}: http://{vm['ip']}/  ({vm['name']})"
    for vm in host_vms(az, scope):
        for n in lab_placement.parse_numbers(vm["numbers"] or ""):
            lines[n] = f"{NAME}-{n}: http://{vm['ip']}:{8765 + n}/  ({vm['name']})"
    return lines


def list_entry_points(az, scope, diagnostic=False):
    """Print each Device's web app address, and which VM runs it."""
    lines = entry_points(az, scope)
    if not lines:
        if not diagnostic:
            print("No Device VMs remain.")
        return False
    for n in sorted(lines):
        print(lines[n], flush=True)


def update_devices(az, scope, state, what_if, assets, ssh_from):
    vms = lab_vms(az, scope)
    if not vms:
        raise RuntimeError("no existing Device VMs: create them with --devices N first")
    revision = fetch_text(release_url("commit.txt"))
    head = command(["git", "-C", ROOT, "rev-parse", "HEAD"], True).stdout.strip()
    if revision != head:
        raise RuntimeError("the published Linux release is not this checkout's commit; "
                           "push, run the Lab Device release workflow (gh workflow run lab-device.yml) and wait for it, then --update")
    digest = fetch_text(release_url(RELEASE_ASSET + ".sha256")).split()[0]
    if what_if:
        print(f"Would update {len(vms)} existing VMs to {revision[:12]} and serve HTTP on port 80.")
        return
    script = (HERE / "azure/update-device.sh").read_text(encoding="utf-8")
    for name, value in (("RELEASE_URL", release_url(RELEASE_ASSET)), ("RELEASE_SHA256", digest),
                        ("REVISION", revision)):
        script = script.replace(f"@{name}@", shlex.quote(value))
    path = state / "update-device.sh"
    path.write_text(script, encoding="utf-8", newline="\n")
    command([az, "network", "nsg", "rule", "update", *scope, "--nsg-name", "ba-lab-nsg",
             "--name", "lab-web", "--destination-port-ranges", "80", "8766-8999", "-o", "none"])

    def one(vm):
        result = json.loads(command([az, "vm", "run-command", "invoke", *scope,
            "--name", vm["name"], "--command-id", "RunShellScript", "--scripts", "@" + str(path),
            "-o", "json"], True).stdout)
        output = "\n".join(item.get("message", "") for item in result.get("value", []))
        if f"UPDATED_COMMIT={revision}" not in output:
            raise RuntimeError(f"{vm['name']} update failed: {output[-1800:]}")
        print(f"Updated {vm['name']}: http://{vm['ip']}/", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(one, vms))
    if assets:
        # Use the same verified SSH/front-end upload as --devices. The controller
        # may have moved networks since the original deployment.
        command([az, "network", "nsg", "rule", "update", *scope, "--nsg-name", "ba-lab-nsg",
                 "--name", "lab-private-ssh", "--source-address-prefixes", ssh_from, "-o", "none"])
        upload_web(az, scope, vms, state / "id_rsa", state, assets)
    (state / "update-result.json").write_text(json.dumps({"revision": revision, "vms": vms}, indent=2))
    print(f"Updated all {len(vms)} existing VMs; identities and state preserved.", flush=True)


def device_number(name):
    found = re.search(r"ba-dev-(\d+)", name)
    return int(found.group(1)) if found else None


def deploy_vms(az, scope, data, key, state, vm_numbers, count, devices, role, size, what_if, message):
    """Create the VMs ba-dev-<number>; `devices` is what each runs (empty: its own
    number; else lab-host's Device numbers). Returns False for a preview."""
    try:
        built = fetch_text(release_url("commit.txt"))
        digest = fetch_text(release_url(RELEASE_ASSET + ".sha256")).split()[0]
    except RuntimeError as error:
        if not what_if:
            raise
        print(f"Preview without a release ({error}).", flush=True)
        built, digest = "none", "0" * 64
    head = command(["git", "-C", ROOT, "rev-parse", "HEAD"], True).stdout.strip()
    if built != head:
        print(f"Using published release {built[:12]} (local checkout {head[:12]}).", flush=True)
    # Always: every Device takes its defaults from the repository's master settings.
    settings = base64.b64encode(device_settings().encode()).decode()
    script = (HERE / "azure" / "device-init.sh").read_text(encoding="utf-8")
    for name, value in (("RELEASE_URL", release_url(RELEASE_ASSET)), ("RELEASE_SHA256", digest),
                        ("COUNT", str(count)), ("NUMBERS", devices), ("LAB_NAME", NAME),
                        ("SETTINGS", settings)):
        script = script.replace(f"@{name}@", shlex.quote(value))
    net = data["network"]
    values = dict(networkCidr=net["cidr"], subnetCidr=net["subnet"], sshFrom=net["ssh_from"], numbers=vm_numbers,
                  vmSize=size, role=role, adminUser="labadmin",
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
            return False
        print(message, flush=True)
        # Each VM's setup script reports its own failure (who it could not see).
        command([az, "deployment", "group", "create", *options, "-o", "none"])
    finally:
        parameters.unlink(missing_ok=True)
    return True


def new_devices(az, scope, count, data, key, state, what_if, assets=None):
    """Set the number of Device VMs to `count`: create the missing numbers
    (Azure-1 … Azure-count) and remove those above it. VMs that stay are not touched."""
    every = json.loads(command([az, "vm", "list", *scope, "--query",
                                "[].{id:id,name:name,tag:tags.\"ba-lab\"}", "-o", "json"], True).stdout)
    have = {device_number(vm["name"]): vm["id"] for vm in every if vm["tag"] == "new-device"}
    others = sorted(vm["name"] for vm in every if vm["tag"] != "new-device")
    remove = {n: i for n, i in have.items() if n > count}
    missing = [n for n in range(1, count + 1) if n not in have]
    if others and count:
        # The retired two-host lab's VMs run Devices named Azure-1 and Azure-2,
        # which the new Devices would take for each other.
        problem = (f"other VMs in the lab group ({', '.join(others)}) may run Devices with the "
                   "same names: remove them first with --tear")
        if not what_if:
            raise RuntimeError(problem)
        print(f"A real run stops here: {problem}.", flush=True)
    kept = len(have) - len(remove)
    if what_if:
        print(f"Would keep {kept}, remove {len(remove)} and create {len(missing)} Device VMs.")
    else:
        print(f"Keeping {kept}, removing {len(remove)}, creating {len(missing)} Device VMs.", flush=True)
        if remove:
            command([az, "vm", "delete", "--ids", *remove.values(), "--yes", "--no-wait"])
        # Their disks, interfaces and IPs go after them; new VMs reuse names.
        busy = set(remove) | set(missing)
        deadline = time.monotonic() + 1200
        while any(device_number(i.rsplit("/", 1)[1]) in busy for i in lab_devices(az, scope)):
            if time.monotonic() > deadline:
                raise RuntimeError("the removed Device VMs were not deleted in 20 minutes")
            time.sleep(10)
    if not missing:
        # Nothing to create; a front end passed in still goes to every Device.
        if assets and count and not what_if:
            upload_web(az, scope, lab_vms(az, scope), key, state, assets)
        return
    names = ", ".join(f"{NAME}-{i}" for i in missing) if len(missing) <= 4 else f"{len(missing)} Devices"
    if not deploy_vms(az, scope, data, key, state, missing, count, "", "new-device", data["devices_vm_size"], what_if,
                      f"Creating {names}. Each VM finishes only when its Device is in the Session with "
                      "direct paths to other Devices; that takes a few minutes."):
        return
    print(f"Connected: {names} are in your Session and connected to each other. "
          "Remove them with --devices 0 or --tear.", flush=True)
    if assets:
        upload_web(az, scope, lab_vms(az, scope), key, state, assets)
    else:
        print("No front end was copied (pass --web-assets); each Device still serves its API.", flush=True)


class HostOps:
    """lab_placement's ops on Azure: VMs through az, lab-host over SSH (the host keys
    come through Azure, as for the front-end copy)."""

    def __init__(self, az, scope, data, key, state, count):
        self.az, self.scope, self.data, self.key, self.state, self.count = az, scope, data, key, state, count
        self.known = state / "known_hosts"
        self.vms = {vm["name"]: vm for vm in host_vms(az, scope)}

    def trust(self):
        trust_hosts(self.az, self.scope, list(self.vms.values()), self.state)

    def ssh(self, host, remote):
        ip = self.vms[host.name]["ip"]
        result = subprocess.run(["ssh", *ssh_options(self.key, self.known), f"labadmin@{ip}", remote],
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(f"{host.name}: {remote} failed: {result.stderr.strip()[-400:]}")
        return result.stdout

    def create(self, numbers):
        taken = {device_number(name) for name in self.vms}
        number = next(i for i in range(1, 1000) if i not in taken)
        name = f"ba-dev-{number}"
        deploy_vms(self.az, self.scope, self.data, self.key, self.state, [number], self.count,
                   lab_placement.format_numbers(numbers), "device-host", self.data["host_vm_size"], False,
                   f"Creating {name} for Devices {lab_placement.format_numbers(numbers)}; the Devices start as "
                   "its memory allows.")
        self.vms = {vm["name"]: vm for vm in host_vms(self.az, self.scope)}
        self.trust()
        host = lab_placement.Host(name, self.vms[name]["ip"])
        # Record this VM immediately; a later VM's deployment may fail before
        # the overall placement run reaches its final tag refresh.
        self.tag(host, numbers)
        return host

    def set_target(self, host, numbers):
        self.ssh(host, f"sudo lab-host set {lab_placement.format_numbers(numbers) or chr(39) * 2}")
        self.tag(host, numbers)

    def tag(self, host, numbers):
        # `az vm update --set` reads a lone number such as 1 as an integer and refuses it as a tag.
        vm = command([self.az, "vm", "show", *self.scope, "--name", host.name, "--query", "id", "-o", "tsv"], True).stdout.strip()
        command([self.az, "tag", "update", "--resource-id", vm, "--operation", "Merge", "--tags",
                 f"ba-lab-devices={lab_placement.format_numbers(numbers)}", "-o", "none"])

    def status(self, host):
        return json.loads(self.ssh(host, "sudo lab-host status"))

    def delete(self, host):
        command([self.az, "vm", "delete", *self.scope, "--name", host.name, "--yes"])
        number = device_number(host.name)
        deadline = time.monotonic() + 1200
        while any(device_number(i.rsplit("/", 1)[1]) == number for i in lab_devices(self.az, self.scope)):
            if time.monotonic() > deadline:
                raise RuntimeError(f"{host.name} was not deleted in 20 minutes")
            time.sleep(10)
        self.vms.pop(host.name, None)

    def sleep(self, seconds):
        time.sleep(seconds)


def packed_devices(az, scope, count, data, key, state, what_if, assets=None, max_per_vm=None):
    """Set the Device count, bounded by the optional per-VM cap and memory limit."""
    every = json.loads(command([az, "vm", "list", *scope, "--query",
                                "[].{name:name,tag:tags.\"ba-lab\"}", "-o", "json"], True).stdout)
    others = sorted(vm["name"] for vm in every if vm["tag"] != "device-host")
    if others and count:
        problem = (f"VMs that run one Device each exist ({', '.join(others)}): remove them first with "
                   "--one-per-vm --devices 0 (or --tear); their Devices have the same names")
        if not what_if:
            raise RuntimeError(problem)
        print(f"A real run stops here: {problem}.", flush=True)
    hosts = [lab_placement.Host(vm["name"], vm["ip"], lab_placement.parse_numbers(vm["numbers"] or ""))
             for vm in host_vms(az, scope)]
    lab_placement.validate_limit(hosts, count, max_per_vm)
    if what_if:
        have = sorted(n for h in hosts for n in h.numbers)
        print(f"Would keep {len([n for n in have if n <= count])} of {len(have)} Devices on {len(hosts)} VMs, "
              f"remove {len([n for n in have if n > count])} and start {len(set(range(1, count + 1)) - set(have))} "
              f"more (on existing VMs while they have room, then on new {data['host_vm_size']} VMs). "
              "Empty VMs are deleted.")
        if max_per_vm:
            print(f"At most {max_per_vm} Devices per VM; memory may allow fewer. "
                  f"At least {(count + max_per_vm - 1) // max_per_vm} VMs are needed for {count} Devices.")
        return
    ops = HostOps(az, scope, data, key, state, count)
    if ops.vms:
        trust_hosts(az, scope, list(ops.vms.values()), state)
        # SSH to the existing VMs from where the controller is now.
        command([az, "network", "nsg", "rule", "update", *scope, "--nsg-name", "ba-lab-nsg",
                 "--name", "lab-private-ssh", "--source-address-prefixes", data["network"]["ssh_from"], "-o", "none"])
    lab_placement.set_count(ops, hosts, count, max_per_vm)
    for host in hosts:
        ops.tag(host, host.numbers)
    problems = lab_placement.check_connected(ops, hosts, count) if count else {}
    if assets and hosts:
        upload_web(az, scope, [ops.vms[h.name] for h in hosts], key, state, assets)
    if count:
        print(f"{count} Devices on {len(hosts)} VMs", flush=True)
    if problems:
        first = "; ".join(f"{NAME}-{n}: {text}" for n, text in list(problems.items())[:8])
        raise RuntimeError(f"{len(problems)} Devices are not connected yet: {first}")


def run_host_status(az, scope, name, single_device=0):
    # Run Command returns only the last 4 KiB. Compress the per-Device JSON
    # and label it so it can be extracted from Azure's stdout/stderr wrapper.
    probe = (HERE / "azure/status.py").read_text(encoding="utf-8")
    script = f"python3 - {single_device} <<'PY'\n{probe}\nPY\n"
    result = json.loads(command([az, "vm", "run-command", "invoke", *scope,
        "--name", name, "--command-id", "RunShellScript", "--scripts", script, "-o", "json"], True).stdout)
    output = "\n".join(item.get("message", "") for item in result.get("value", []))
    match = re.search(r"^LAB_STATUS=([A-Za-z0-9+/=]+)$", output, re.MULTILINE)
    if not match:
        raise RuntimeError(f"Run Command returned no complete lab status: {output.strip()[-400:]}")
    return json.loads(gzip.decompress(base64.b64decode(match.group(1), validate=True)))


def lab_status(az, scope, diagnostic=False):
    """Read Device state and memory from every lab VM."""
    vms = host_vms(az, scope) + [dict(vm, single_device=device_number(vm["name"])) for vm in lab_vms(az, scope)]
    vms.sort(key=lambda vm: device_number(vm["name"]))
    if not vms:
        if not diagnostic:
            print("No Device VMs remain.")
        return False
    failed = []
    for vm in vms:
        try:
            status = run_host_status(az, scope, vm["name"], vm.get("single_device", 0))
        except (OSError, EOFError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
            print(f"{vm['name']} ({vm['ip']}): status unavailable: {exc}", file=sys.stderr, flush=True)
            failed.append(vm["name"])
            continue
        limit = f" (limit {status['limit_percent']} %)" if "limit_percent" in status else ""
        print(f"{vm['name']} ({vm['ip']}): Devices {status.get('up') or 'none'} up, "
              f"{status.get('waiting') or 'none'} waiting, memory {status.get('memory_percent')} %"
              f"{limit}"
              + (f", error: {status['error']}" if status.get("error") else ""), flush=True)
        for n, view in sorted(status.get("devices", {}).items(), key=lambda item: int(item[0])):
            if view.get("state") != "authorized" or not view.get("connected"):
                print(f"  {NAME}-{n}: state {view.get('state')}, {view.get('connected', 0)} direct paths")
    if failed:
        raise RuntimeError(f"could not read status from {', '.join(failed)}")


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
    global VERBOSE
    parser = argparse.ArgumentParser(
        prog="deploy azure",
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="The action is a plain word: deploy azure status, list, update, tear, devices N, add N, region [NAME].")
    parser.add_argument("--verbose", action="store_true", help="show subprocess names and original command errors")
    parser.add_argument("--subscription", help="default: AZURE_SUBSCRIPTION from .env")
    parser.add_argument("--resource-group", help="work in this existing resource group instead of a region's ba_<region> (its Devices are named Azure-N)")
    parser.add_argument("--region", nargs="?", const="", metavar="NAME",
                        help="work in this Azure region, in its own resource group ba_<region> (created if missing; "
                             "its Devices are named <region>-1 …); without a name: query VM regions for the selected subscription. "
                             "--devices 0, --list, --status and --update without --region cover every region")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--devices", type=int, metavar="N",
                      help="set the number of Devices to N (Azure-1 … Azure-N), several to a VM: a VM runs Devices until "
                           "its memory use reaches 65 %%, then the next VM takes over; they join the invitation in "
                           "device.config. Extra Devices are removed, highest first (0 removes all)")
    mode.add_argument("--add", type=int, metavar="N",
                      help="add N Devices to the ones already there (--devices with the current count plus N)")
    parser.add_argument("--add-limit", type=int, metavar="N",
                        help="with --add: stop at N Devices in this region, leaving larger labs unchanged")
    mode.add_argument("--status", action="store_true", help="what each VM that runs several Devices reports via Azure Run Command")
    mode.add_argument("--tear", action="store_true", help="delete everything in the lab resource group")
    mode.add_argument("--list", action="store_true", help="list every Device's web app address (the entry points)")
    mode.add_argument("--update", action="store_true", help="update the published release and web UI on existing VMs")
    parser.add_argument("--one-per-vm", action="store_true",
                        help="with --devices: one small VM per Device (Azure-N on ba-dev-N) instead of several to a VM")
    parser.add_argument("--max-per-vm", type=int, metavar="N",
                        help=f"with --devices: at most N Devices per host VM (default {MAX_PER_VM}); memory may allow fewer. "
                             "Does not migrate existing Devices between VMs.")
    parser.add_argument("--web-assets", type=Path, metavar="DIR",
                        help="with --devices or --update: the built front end (index.html …) to copy to every Device")
    parser.add_argument("--all", action="store_true",
                        help="with status, list or update: every region's lab (what they do without --region)")
    parser.add_argument("--yes", action="store_true", help="with --tear: do not ask for confirmation")
    parser.add_argument("--what-if", action="store_true", help="preview only; change nothing")
    parser.add_argument("--ssh-from", help="controller public IPv4 /32; detected if omitted")
    args = parser.parse_args(verbs(sys.argv[1:]))
    VERBOSE = args.verbose
    if args.all and (args.region or args.resource_group or not (args.status or args.list or args.update)):
        parser.error("--all goes with status, list or update alone, not with --region, --resource-group, devices or tear")
    if args.region != "" and not (args.devices is not None or args.add or args.status or args.tear or args.list or args.update):
        parser.error("choose one of --devices, --add, --status, --tear, --list, --update (or --region alone to list regions)")
    if args.devices is not None and args.devices < 0:
        parser.error("--devices takes 0 or more")
    if args.add is not None and args.add < 1:
        parser.error("--add takes 1 or more")
    if args.add_limit is not None and (not args.add or args.add_limit < 1):
        parser.error("--add-limit requires --add and a positive limit")
    if args.max_per_vm is not None:
        if args.max_per_vm < 1:
            parser.error("--max-per-vm must be at least 1")
        if args.devices is None or args.one_per_vm:
            parser.error("--max-per-vm requires --devices and cannot be combined with --one-per-vm")
    # .env in the folder you run from (the OpenSound wrapper runs from its
    # checkout), then this repository's; see .env.example.
    for env in dict.fromkeys([Path.cwd() / ".env", ROOT / ".env"]):
        load_env(env)
    subscription = args.subscription or os.environ.get("AZURE_SUBSCRIPTION")
    if args.region and args.resource_group:
        parser.error("--region chooses the resource group: use one of --region and --resource-group")
    if args.region and not re.fullmatch(r"[a-z0-9]+", args.region):
        parser.error("--region takes an Azure region name (see --region alone)")
    if not subscription:
        parser.error("set AZURE_SUBSCRIPTION in .env (see .env.example)")
    if args.devices or args.add:
        try:
            device_settings()
        except ValueError as error:
            parser.error(str(error))
    az = shutil.which("az")
    if not az:
        parser.error("Install Azure CLI and sign in with az login")
    if args.region == "":
        list_regions(az, subscription, args.one_per_vm)
        return
    if args.resource_group:
        targets = [(args.resource_group, None)]
    elif args.region or args.tear or args.devices or args.add:
        region = args.region or DEFAULT_REGION
        targets = [(f"ba_{region}", region)]
    else:
        # --devices 0, --list, --status and --update without --region: every region's lab.
        found = json.loads(command([az, "group", "list", "--subscription", subscription, "--query",
                                    "[?starts_with(name, 'ba_')].{name:name,location:location}", "-o", "json"], True).stdout)
        targets = [(g["name"], g["location"]) for g in sorted(found, key=lambda g: g["name"])]
        if not targets:
            print("No lab resource groups (ba_<region>) exist.")
    failed = []
    for resource_group, region in targets:
        if len(targets) > 1:
            print(f"== {resource_group}", flush=True)
            try:
                work(args, az, subscription, resource_group, region)
            except RuntimeError as exc:  # the other regions still get their turn
                print(f"{resource_group}: {exc}", file=sys.stderr, flush=True)
                failed.append(resource_group)
        else:
            work(args, az, subscription, resource_group, region)
    if failed:
        raise RuntimeError(f"failed in {', '.join(failed)}")


def work(args, az, subscription, resource_group, region):
    """Every Device-count operation ends with the list, then status."""
    scope = ["--subscription", subscription, "--resource-group", resource_group]
    if args.add:
        exists = command([az, "group", "exists", *scope], True).stdout.strip() == "true"
        current = len(entry_points(az, scope)) if exists else 0
        args.devices = current + args.add
        if args.add_limit is not None:
            if current >= args.add_limit:
                print(f"{resource_group}: already at {current} Devices, skipping.")
                return
            args.devices = min(args.devices, args.add_limit)
    if args.devices is None:
        return work_group(args, az, subscription, resource_group, region)
    try:
        empty_group = work_group(args, az, subscription, resource_group, region) is False
    except Exception:
        # A failed change is when these diagnostics are especially useful.
        # Preserve its original error if either diagnostic also fails.
        device_diagnostics(az, scope, preview=args.what_if)
        raise
    failed = device_diagnostics(az, scope, empty_group, args.what_if)
    if failed:
        raise RuntimeError("could not read post-change " + " and ".join(failed))


def device_diagnostics(az, scope, empty_group=False, preview=False):
    if preview:
        print("Preview only. Showing current state.")
    failed = []
    empty = 0
    for label, read in (("Device list", list_entry_points), ("Status", lab_status)):
        try:
            if empty_group or read(az, scope, True) is False:
                empty += 1
        except Exception as exc:
            print(f"{label} unavailable: {exc}", file=sys.stderr, flush=True)
            failed.append(label.lower())
    if empty == 2:
        print("No Device VMs remain.", flush=True)
    return failed


def work_group(args, az, subscription, resource_group, region):
    """The requested action in one resource group; `region` names its Devices (None: Azure)."""
    global NAME
    NAME = region or "Azure"
    scope = ["--subscription", subscription, "--resource-group", resource_group]
    if command([az, "group", "exists", *scope], True).stdout.strip() != "true":
        if args.devices == 0:
            print(f"{resource_group} does not exist: no Devices to remove.")
            return False
        if not args.devices or not region:
            raise RuntimeError(f"no lab in {resource_group}: create one with --devices N")
        if args.what_if:
            print(f"Would create resource group {resource_group} in {region} and set up {args.devices} Devices there.")
            return False
        print(f"Creating resource group {resource_group} in {region}.", flush=True)
        command([az, "group", "create", *scope[:2], "--name", resource_group, "--location", region, "-o", "none"])
    if args.status:
        lab_status(az, scope)
        return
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
    if args.list:
        list_entry_points(az, scope)
        return
    if args.update and args.web_assets and not key.exists():
        raise RuntimeError(f"the existing lab's SSH key is missing: {key}")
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
    if args.update:
        update_devices(az, scope, state, args.what_if,
                       args.web_assets.resolve() if args.web_assets else None, str(network))
        return
    if subprocess.run([az, "bicep", "version"], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode:
        command([az, "bicep", "install"])
    assets = args.web_assets.resolve() if args.web_assets else None
    if args.one_per_vm:
        new_devices(az, scope, args.devices, data, key, state, args.what_if, assets)
    else:
        packed_devices(az, scope, args.devices, data, key, state, args.what_if, assets, args.max_per_vm or MAX_PER_VM)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"Azure lab failed: {exc}", file=sys.stderr)
        sys.exit(1)
