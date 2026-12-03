# Azure Session lab

Copy `.env.example` to `.env` in the sibling OpenSound checkout and fill in
`AZURE_SUBSCRIPTION` and `AZURE_RESOURCE_GROUP`. Git ignores `.env`; keep it
private. The Session the Devices join is the saved Session in the master
`src/device/configuration/device.config`. Then, on macOS, Linux or Windows:

```sh
python3 ./azure-lab.py --devices 20
python3 ./azure-lab.py --devices 0
python3 ./azure-lab.py --tear
```

Variables already set in the environment win over `.env`, and
`--subscription` and `--resource-group` win over both. Run from this
repository instead (`python3 tests/lab/azure.py …`), the script reads `.env`
here. Add `--what-if` to either mode to preview it without changing anything.

Azure CLI must already be signed in, and the dedicated resource group must
exist. Python 3.11+ and Azure CLI are the only controller prerequisites; there
are no pip dependencies, Docker, VPN, Bastion or registry.

The lab's Device UDP rule accepts peers from any IP, and the normal Azure
outbound rules allow UDP to any Internet IP. SSH remains restricted to the
controller's /32. This supports ordinary Internet peers, including ones behind
NAT; it does not restrict Device connectivity to the private Azure subnet.

## New Devices: `--devices N`

`--devices N` replaces any earlier Device VMs with N new ones, `ba-dev-1` …
`ba-dev-N`, whose Devices are **Azure-1** … **Azure-N** (given names,
`BA_DEVICE_GIVEN_NAME`, which the app shows). They join
the Session saved in the master settings. Each is a new Device: a new VM, a new identity and no
saved Session. Nothing is built on them. Each downloads the published Linux
release (below), checks its SHA-256 and runs it as the `ba-device` systemd
service with its state in `/var/lib/ba-device`. `--devices 0` removes them.

**Connection check.** The deployment succeeds only when every new Device is
in the Session and sees all the others. Every 2 s, `bin/lab-device` writes
`lab-status.json` in its state folder: its Session state, how many Devices it
has a direct path to, and the names of the Devices it heard from in the last
few seconds. Each VM's setup script (`azure/device-init.sh`) waits up to
15 minutes until its Device is admitted, has a direct path, and has heard from
every other Azure-1 … Azure-N. Otherwise it fails and says what was missing,
and so does the deployment. The VMs stay for diagnosis
(`journalctl -u ba-device`).

Because the check goes by name, `--devices` refuses to run while other VMs in
the group may run Devices with the same names (the retired two-host lab's
`ba-lab-1` and `ba-lab-2` ran Azure-1 and Azure-2). Remove them with `--tear`.
Devices from earlier runs stay in the Session's memory as disconnected
Devices; Forget them in the app.

The Devices take their defaults from the repository's master
`src/device/configuration/device.config`, which `azure-lab.py` always copies
to each VM before the Device starts (`/etc/ba-device-master.config`); only the
identity seed and the name are set per VM. The master holds the Session's
invitation; Azure keeps it in the setup script's protected settings, which it
encrypts and never shows. A VM's disk, network interface and public IP are
deleted with it.

The size is `devices_vm_size` in `lab.json`: `Standard_D1_v2` (1 vCPU,
3.5 GB), the smallest size this subscription's policy allows; its policy also
denies scale sets. The region's quota is 50 vCPUs, so at most 50 Devices.

## Web app on every Device

Every Device VM also runs the web service (`src/webapp`) in its open mode, on
standard HTTP port 80 on its own public IP, and the lab's
firewall allows port 80 from anywhere, with no login. That is
deliberate: anyone with the address can open a lab Device's web app and use
it, so use a Session you don't mind that for. `--devices N` copies the built
front end to each VM after the Devices connect (the OpenSound `azure-lab.py`
builds `builds/WebApp` and passes it with `--web-assets DIR`; the core's script
serves the API only without it) and prints the addresses. `--list` prints them
again:

```
Azure-1: http://20.1.2.3/
```

Open one to see that Device's neighbours, chat and settings. The page is plain
HTTP. Open mode still requires a request to come from the page itself (its
Origin is its own Host), so other websites cannot command a Device through
your browser. The VM's SSH host key, used for the front-end copy, reaches the
script through Azure (the setup output), not from the network.

The systemd service remains the unprivileged `ba-device` user;
`AmbientCapabilities=CAP_NET_BIND_SERVICE` lets it bind HTTP port 80.

## `--tear`

`--tear` lists everything in the lab resource group and deletes it after you
type the group's name (`--yes` skips the question). The group itself stays.

## The release

`.github/workflows/lab-device.yml` runs on every push to `main` that changes
the core, and on demand (`gh workflow run lab-device.yml`). On Ubuntu 24.04
x86-64 it installs the pinned toolchain (`azure/toolchain.sh`) and builds the
release (`azure/release.sh`): the core, its dependencies, Elixir's runtime and
ERTS, about 40 MB unpacked, with `bin/lab-device`. It boots it once as a fresh
Device, then uploads it to the rolling `lab-device` prerelease with its SHA-256
and `commit.txt`. `--devices` says which commit that is when it differs from
your checkout. `bin/lab-device` keeps Erlang distribution off, as every Device
does, so it does not use relx's start script.

## Access and network

The network is in `lab.json` and `azure/network.bicep`. Device UDP is allowed
only on the private lab subnet. SSH (user `labadmin`) is allowed only from the
controller's public IPv4, which the script detects through ipify; use
`--ssh-from A.B.C.D/32` to specify it. All other inbound traffic is denied.
Each VM has a Standard public IP for SSH and outbound downloads. The SSH key
is under ignored `builds/azure-lab/SUBSCRIPTION_ID/RESOURCE_GROUP/`; keep it
private.

The Devices reach the Session through the Reception in its invitation. They
carry new identities and the Session's own traffic, and none of your saved
identities, Sessions or audio.

VMs, disks and public IPs incur Azure charges while they exist. Remove the
Devices with `--devices 0`, or everything with `--tear`. No automatic shutdown
or deletion is configured.
