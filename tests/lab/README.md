# Azure Session lab

Copy `.env.example` to `.env` in the sibling OpenSound checkout and fill in
`AZURE_SUBSCRIPTION`, `AZURE_RESOURCE_GROUP` and `BA_LAB_INVITATION` (the
`beamaudio://` invitation to your Session). Git ignores `.env`; keep it
private. Then, on macOS, Linux or Windows:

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

## New Devices: `--devices N`

`--devices N` replaces any earlier Device VMs with N new ones, `ba-dev-1` …
`ba-dev-N`, whose Devices are **Azure-1** … **Azure-N** (given names,
`BA_DEVICE_GIVEN_NAME`, which the app shows). They join
`BA_LAB_INVITATION`. Each is a new Device: a new VM, a new identity and no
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

Every Device starts from the repository's master `src/device/configuration/settings.config`, which
`azure-lab.py` always copies into the VM's state directory before the Device
starts; only the identity seed, the invitation and the name are set per VM.

Azure keeps the invitation in the setup script's protected settings, which it
encrypts and never shows. A VM's disk, network interface and public IP are
deleted with it.

The size is `devices_vm_size` in `lab.json`: `Standard_D1_v2` (1 vCPU,
3.5 GB), the smallest size this subscription's policy allows; its policy also
denies scale sets. The region's quota is 50 vCPUs, so at most 50 Devices.

## Web app on every Device: `--tunnel`

Every Device VM also runs the web service (`src/webapp`), listening on
`127.0.0.1` only, on port 8765 + the VM's number (Azure-1: 8766, Azure-2:
8767 …). Nothing is opened to the Internet: the web app has full control of its
Device. `--devices N` copies the built front end to each VM afterwards (the
OpenSound `azure-lab.py` builds `builds/WebApp` and passes it with
`--web-assets DIR`; the core's script serves the API only without it). The
VM's SSH host key reaches the script through Azure (the setup output), not from
the network.

```sh
python3 ./azure-lab.py --tunnel
```

opens an SSH tunnel to every Device and prints one URL each
(`http://127.0.0.1:8766/` …); open one to see that Device's neighbours, chat
and settings. Control-C closes the tunnels. The tunnel uses the same local
port as the VM's, because the browser's Host check requires it. SSH accepts
only the controller IP that deployed last (`--ssh-from`).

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
