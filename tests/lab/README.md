# Azure Session lab

Copy `.env.example` to `.env` in the sibling OpenSound checkout and fill in
`AZURE_SUBSCRIPTION`. Git ignores `.env`; keep it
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

`--devices N` sets the number of Devices to N, Azure-1 … Azure-N, **several to a VM**.
Each host VM (`ba-dev-1` …, size `host_vm_size` in `lab.json`: `Standard_D2_v3`, 2 vCPU and 8 GB) runs
`lab-host` (`azure/lab-host`), which starts the Devices it was given one at a time as
long as the VM's memory use is under 65 %, and reports the rest as waiting. The script
gives a VM every missing number; what it cannot run goes to the next VM, a new one when
needed. Fewer Devices: the highest numbers stop first, and a VM left with none is
deleted. The same N again changes nothing.

A Device is the systemd unit `ba-device@N` with its own state folder and identity
(`/var/lib/ba-device/N`) and web port 8765 + N. Each is a new Device with no saved
Session. The VMs download the published Linux release (below), check its SHA-256 and
take their defaults from the master `device.config`, which holds the Session's invitation.

Which Devices a VM runs is its tag `ba-lab-devices` (for example `1-25`; the VM's own
`lab-host status` is the truth). By hand on a VM: `sudo lab-host status`,
`sudo lab-host set 1-10`.

```sh
python3 ./azure-lab.py --devices 60    # fills VMs, copies the front end, prints every address
python3 ./azure-lab.py --devices 50 --max-per-vm 25  # at least two VMs, at most 25 Devices each
python3 ./azure-lab.py --list          # Azure-N: http://IP:PORT/  (the VM)
python3 ./azure-lab.py --status        # per VM: up, waiting, memory, CPU and load
```

`--max-per-vm N` caps assignments to each host VM for that command. The memory
limit still applies, so a VM may run fewer. Without the option, placement uses
the existing memory-only policy; repeat the option when growing the lab.
Existing assignments are kept, free room is filled first, and new VMs take the
remaining Devices. Each VM's assignment is recorded in its `ba-lab-devices`
Azure tag and its local `lab-host` target, so shrinking or `--devices 0` does
not need the original cap. Empty VMs are deleted.

A lower cap does not automatically move existing Devices between VMs: if a VM
would remain above the requested cap, the command refuses before placement
changes. Reduce the Device count to fit first, then grow with the cap. This
preserves identities of Devices that stay; removed Devices are not promised
the same identity if created again elsewhere. Use `--what-if` to preview.
`--max-per-vm` requires `--devices` and cannot accompany `--one-per-vm`.

Every `--devices N` operation finishes with the Device list first and status
last, including unchanged counts and zero. Failed operations also attempt both
diagnostics. With `--what-if`, these diagnostics describe the current state,
not the proposed placement.

`--status` uses your existing `az login` session and reads the VM's status
through Azure Run Command. It needs no local SSH key or SSH firewall rule
change. Both VM modes report CPU busy percentage sampled over one second,
1/5/15-minute load averages and logical CPU count, alongside Device and memory
state. The probe is sent with each request, so existing VMs need no new release.
A resource group with no Device VMs is reported as empty.

New lab releases also install `ba-lab-resources.service` on each VM (both VM
modes). This independent process samples host CPU and memory every second,
including while Devices start, stop or wait. Each CPU value uses the change in
Linux CPU counters over that interval; memory uses `MemAvailable`. Actual
interval lengths are printed so scheduling delays on an overloaded VM remain
visible. Samples have UTC timestamps; controller commands and multi-Device
host start/stop actions also log their start and finish times in UTC.

`--status` and the automatic final status print up to the latest 60 samples,
duration-weighted average CPU, peak CPU and peak memory. Azure's 4 KiB Run
Command output limit may reduce the number returned; omitted samples are
reported. The sampler writes every sample to the systemd journal independently
of status requests. On the VM, use `sudo journalctl -u ba-lab-resources.service
--since '2026-12-07 00:00:00 UTC'` for a longer timeline, and
`sudo journalctl -u ba-lab-host.service` for Device start/stop events (subject
to the VM's journal retention).

This needs a newly published lab release on the VM. Create new VMs from that
release, or use `--update` for existing one-Device VMs; the existing updater
does not support multi-Device VMs. Older releases still provide the one-second
on-demand CPU reading and explicitly report that background samples are absent.

`--devices` ends only when every Device is in the Session with direct paths to two others
(a Device keeps only a few neighbours, never all N), and says which are not.
`--one-per-vm --devices N` is the earlier mode: one small VM (`devices_vm_size`) per
Device, Azure-N on `ba-dev-N`, web app on port 80. The two modes cannot be mixed: remove
one kind (`--devices 0`) before the other.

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

## Regions: `--region`

```bash
python3 ./azure-lab.py --region                          # lists ten regions (Europe, US, Japan, Australia)
python3 ./azure-lab.py --region australiaeast --devices 5
python3 ./azure-lab.py --region australiaeast --status    # also --list, --update, --tear
```

With `--region NAME` the lab lives in its own resource group `ba_NAME`, created on
first use in that region. The default region is `swedencentral` (group
`ba_swedencentral`), so `--devices N` alone works there. Devices are named
`NAME-1 … NAME-N` and `--devices N` counts only that region's Devices. Each region has its
own network, SSH key and state folder; the Devices of all regions join the same Session
over the Internet. **`--devices 0`, `--list`, `--status` and `--update` without `--region` cover every `ba_*`
resource group** (`--devices 0` removes all Devices); with `--region` only that region's.
`--tear` and `--devices N` act on `--region`, or the default region. `--resource-group NAME` still
works for an older, existing group (its Devices are named `Azure-N`). A region can be
refused by the subscription's policy or lack quota or the VM size (Standard_D2_v3): Azure
then says so and `--devices` stops.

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

`.github/workflows/lab-device.yml` runs on demand only (`gh workflow run lab-device.yml`),
when the lab needs newer code. On Ubuntu 24.04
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

## VM sizes

A policy on the subscription's root management group allows only `Standard_D1_v2`,
`D2_v2`, `D2_v3`, `D2_v4`, `D5_v2` and `D2_v5`; any other size is refused at deployment
(`RequestDisallowedByPolicy`). Each size has its own 50 vCPU quota here, and the region
allows 50 vCPUs in all. `D5_v2` (16 vCPU, 56 GB) is the largest. All of these boot
Generation 1 images.

