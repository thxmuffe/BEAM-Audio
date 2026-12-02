# Two-host Azure Session lab

From the sibling OpenSound checkout, in Git Bash or PowerShell:

```sh
python ./azure-lab.py --subscription SUBSCRIPTION --resource-group LAB_RESOURCE_GROUP
```

Azure CLI must already be signed in, and the dedicated resource group must
exist. Python 3.11+, Azure CLI and OpenSSH are the only controller prerequisites;
there are no pip dependencies. The wrapper invokes this repository's
`tests/lab/azure.py`. It previews, deploys two Ubuntu 24.04 VMs, installs pinned
Erlang/Elixir/rebar3, builds the same core revision on both hosts and runs the
existing real headless Device probe over SSH.
It requires no Docker, VPN, Bastion or registry. The Devices exit after the test;
the VMs remain available for the next run.

Add `--what-if` to preview without creating resources. The script detects the
controller's public IPv4 through ipify; use `--ssh-from A.B.C.D/32` to specify it.
Each VM has a Standard public IP for SSH and explicit outbound package downloads.
SSH is allowed only from that one controller IP. Device UDP is allowed only
on the private lab subnet; all other inbound traffic is denied.
The SSH host keys are obtained through authenticated Azure VM Run Command,
then checked strictly on subsequent SSH connections.

Session bootstrap explicitly uses the application's existing shared Reception,
`wss://beamaudio.onrender.com/reception`, configured in `lab.json`. This sends
only fresh disposable Device identities, Session signalling and synthetic test
messages; it uses none of the user's saved identities, Sessions or audio.
There is no Reception deployment or TLS workaround: the runtime accepts plain
`ws://` only on loopback. Direct UDP is checked separately and uses the private
Azure addresses; public STUN is disabled for these test Devices.

Topology and VM size are in `lab.json`. Generated parameters, SSH keys, verified
host keys, runtime config and `result.json` are under ignored
`builds/azure-lab/SUBSCRIPTION_ID/RESOURCE_GROUP/`. Keep these keys private.
The source bundle is the checkout's committed revision plus current `tests/lab/`
files and their shared `tests/control/session_device.py` helper. Other
uncommitted changes are excluded. Re-running the same command
updates the lab, prepares the builds incrementally and tests again.
The first build takes several minutes. A failure leaves resources for diagnosis;
the script never deletes a resource group automatically.

The test checks two distinct Device identities, Session admission, a connected
direct UDP graph from both publishers and chat delivery in both directions. It
does not test native audio, speaker timing, Internet/NAT conditions or continued
delivery after Reception stops. It creates fresh disposable Device identities.

For core-only use:

```sh
python tests/lab/azure.py --subscription SUBSCRIPTION --resource-group LAB_RESOURCE_GROUP
```

For another prepared private environment, `lab.py render`, `lab.py what-if` and
`lab.py run` remain available. Stage the same core build and probe on both
hosts at `/opt/beam-audio`, configure a reachable TLS Reception URL in
`lab.json`, and establish verified SSH access before `run`. Runtime
configs can supply `ssh` per host and `ssh_options` for the controller. With a
local build and Reception on 127.0.0.1:8765, `lab.py run --local` checks loopback
only; it does not count as a cross-host test.

VMs, disks and public IPs incur Azure charges while retained. To stop compute
charges, deallocate both lab VMs; their disks and public IPs still cost money.
Delete the dedicated group when the environment is no longer needed, after
checking its contents. No automatic shutdown or deletion is configured.
