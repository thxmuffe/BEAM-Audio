# Private multi-host Session lab

The same real headless BEAM Audio Device runtime used in the existing Session
regression runs as ordinary Linux processes. Start with two hosts and one
Device per host. No Docker, Kubernetes, public guest IPs or OpenSound UI are
required. Reception is only a disposable bootstrap fixture for this test.

- `lab.yaml`: private topology, host IPs, Devices per host and test budget.
- `azure/main.bicep`: private VNet/subnet, security rules, NICs and Linux VMs.
- `lab.py`: renders ARM parameters, starts Devices over SSH and checks the
  Session. SSH is test control only, not the Device network.

## Prepare and preview

Install Python 3.11+ and PyYAML on the controller and hosts. Check the example
CIDRs against the tenant's networks and set `network.ssh_from` to the approved
private management source. With Azure CLI signed in, run from the BEAM-Audio
root (use `python` on Windows):

```sh
python3 tests/lab/lab.py what-if --subscription SUBSCRIPTION --resource-group LAB_RESOURCE_GROUP
```

OpenSound's root-level `azure-lab.py` runs this same preview. There is no ZIP
or prebuilt JSON. Azure CLI compiles the checked-in Bicep, and the runner
renders parameters from `lab.yaml` in a temporary directory. By default,
`ssh-keygen` makes a temporary preview key; pass `--ssh-public-key FILE` to
preview with the key you intend to deploy. No resources are created.

For a real deployment, use an authorized SSH public key and render the
parameters explicitly. From the BEAM-Audio root:

```sh
python3 tests/lab/lab.py render --user labadmin --ssh-public-key ~/.ssh/id_ed25519.pub \
  > /tmp/ba-lab.parameters.json
az deployment group what-if --subscription "$AZURE_SUBSCRIPTION" \
  --resource-group "$LAB_RESOURCE_GROUP" --template-file tests/lab/azure/main.bicep \
  --parameters @/tmp/ba-lab.parameters.json
```

Use a dedicated resource group in the approved subscription and region.
After checking the preview, use the same command with `create` instead of
`what-if`. To deploy manually, build the Bicep to ARM JSON with
`az bicep build --file tests/lab/azure/main.bicep` and use Azure Portal's custom
template deployment with the same parameters.

The template deliberately **does not** create internet egress, VPN, Bastion,
public SSH or a registry. Before deploying, agree on a controller path to
the new subnet and a way to stage prerequisites and artifacts. If the
organization provides neither, do not deploy this template as-is expecting
to SSH or fetch GitHub from the guests. See Microsoft's
[private subnet guidance](https://learn.microsoft.com/en-us/azure/virtual-network/ip-services/default-outbound-access).
The provided SSH allow rule is not a route. Standard guest and network
charges depend on the subscription and approved staging/access path.

## Run on two hosts

1. Stage the **same revision** of this repository and its Linux build
   prerequisites on both hosts at `/opt/beam-audio` (or use `--remote-root`).
   Build the core with `rebar3 compile` or stage an equivalent build. Use
   [BUILDING.md](../../docs/BUILDING.md) for OTP, Elixir and rebar3. The probe
   starts with a new identity and state directory per Device, and uses the
   host's existing IP as `BA_LOCAL_IP`; it does not provision Linux addresses.
2. On the first host, run the existing Reception fixture in its own terminal.
   Example for the sample config, after staging its dependencies:
   `cd services/reception && BA_RECEPTION_BIND=10.77.1.10 PORT=8765 mix phx.server`.
   It is private to the lab. Stop it after the run. The controller does not
   silently fall back to a public Reception. The Device probe disables public
   STUN for this private-network test.
3. From a controller that can reach both private IPs, verify each SSH host key
   through the approved management path. Ensure the noninteractive SSH user
   can run Python 3, Erlang and the compiler. Run:
   `python3 tests/lab/lab.py run --user labadmin`.
   The runner exits nonzero if membership, the connected UDP graph or chat
   delivery fails. It checks chat from two publishers, without reporting
   one-way latencies from different host clocks. It closes the Devices'
   test-only stdio sessions on exit. Keep private keys and invitations out of
   the lab file and logs.
4. Save the outcome and stop/deallocate the dedicated VMs when finished.
   Azure may still bill for their disks. Remove the dedicated group only when
   authorized and after checking that it contains no unrelated resources.

For an existing build and **local** Reception fixture on 127.0.0.1:8765,
`python3 tests/lab/lab.py run --local` exercises the controller over real
loopback UDP without SSH. It is not a two-host result. Neither profile measures
native audio or represents Internet/NAT conditions.

## Next, after the first Azure pass

- Validate bidirectional signed exchange after deliberately stopping the
  private Reception to prove no bootstrap fallback. Make approved artifact
  staging and startup repeatable before adding an Azure apply wrapper.
- Measure per-host memory, steady and join-wave CPU, ports and packet rates.
  The initial runner caps the total at 16; do not model 10,000 Devices as
  10,000 VMs. Start with several Devices per host, each with its own identity,
  state and UDP ports, and size the next run from measurements.
- Package a Linux foreground Device image only when needed for artifact
  delivery or one network namespace per Device. Pin the runtime revision in
  the artifact, pass per-run config at startup and keep secrets out of the
  image. The existing Reception Dockerfile is for a different component.
