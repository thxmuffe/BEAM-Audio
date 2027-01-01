# Swarm and the Device runtime

The runtime uses local OTP supervision and authenticated scoped messages.
[`network/swarm_link`](network/swarm_link.erl) is the link to one peer and the only
module that knows ICE: connect, close, send, status, diagnostics and link events.
The path owner `swarm_direct_path` decides which links exist and when they expire.
It reaches Reception and gossip only through the `network_events` component, which
also supplies the STUN and TURN servers.
Its `network/swarm_ice_agent` adapter delegates to the pinned ExICE implementation
and retires an agent when its UDP socket reports `enotconn`. The existing path
owner handles reconnection. Keep its delegated callbacks and socket-state
assumption covered when updating ExICE.
Ordinary Devices never obtain Distributed Erlang connectivity. Devices hold
`grant`, `on_air` and `ban` privileges, independent of process placement.

Swarm owns Device networking, independent of the audio runtime and its
clients. [Audio](../Audio/) adds media workers and playback policy.
[Apps](../Apps/) composes the OTP application and supplies the CLI and
native bridges. The local web service has its own rebar3 project.

## Standalone OTP application

With the same Erlang, Elixir and rebar3 tools as the core, run from the
repository root:

```sh
cd src/Swarm
rebar3 compile
rebar3 shell --apps swarm
```

The [application](src/swarm.app.src) starts the shared host with no Devices.
In the shell try:

```erlang
{ok, A} = swarm_device:start(#{name => <<"A">>}),
swarm_device:id(A).
ok = application:stop(swarm).
```

Stopping the application shuts down its Devices. In a standalone VM with
dependencies on the code path, use `application:ensure_all_started(swarm)`.
The launcher configures the VM logger and local bind address. For an embedded
host with its own VM settings see the manual startup example below.

The root build compiles this same application alongside `ba_device`.
Starting `ba_device` starts `swarm` as an OTP dependency. The default
Device belongs to `ba_device`. Stopping it leaves the Swarm host available.

## Source layout

| Folder | Holds |
| --- | --- |
| `src/Swarm/` (top) | Device startup and root supervisor |
| `base/` | configuration, authentication, protocol helpers and scoped state |
| `time/` | UTC, SNTP and clock mapping |
| `network/` | ICE paths, network changes, local IP and Reception connections |
| `session/` | Session lifecycle, invitations, neighbours, chat and Session operations |
| `session/gossip/` | signed records, forwarding and repair |
| `session/requests/` | approvals, privileges and reads |
| `device/` | Network facts, Device state and configuration requests |
| `monitoring/` | Network inspection, counters, summaries and crash notices |
| `api/` | Device command catalogue, dispatch and chat command interface |

[Neighbour policy](session/swarm_neighbour_policy.erl) decides which
contacts to try, when to advance a search, how to reserve slots and when
to retry. It takes monotonic milliseconds and caller-supplied checks for
exclusions and connectivity. [Neighbour management](session/swarm_neighbours.erl)
generates search IDs, queries Reception, probes links, sends introductions,
sets timers and publishes changes in the existing Session process.

The first search at the default target can probe three roots together.
Their callback quotas are 2, 1 and 1 for a fixed second. Progress extends
individual probes only. The overall search deadline stays at 20 seconds.
A lost probe advances the current search. Loss of an
accepted neighbour below target starts repair if no search is running.
A Device with enough neighbours also keeps one [outside link](session/swarm_outside_link.erl)
to a random contact from Reception, so a group that filled up among itself is not cut off.
The default target is seven, with room for incoming requests up to fourteen
active and reserved slots combined.

The [neighbour replays](../../tests/Swarm/unit/swarm_neighbour_replay_tests.erl)
exercise the production policy with fixed search IDs, timestamps and link
observations. Run `rebar3 eunit --module=swarm_neighbour_replay_tests`.
A live candidate needs admission before it counts as present. A previously
accepted link can return through restoration if capacity and exclusions allow.

### Runtime neighbour preferences

Use the [CLI](../Apps/cli/README.md#neighbour-experiments) or the Device API
in an active Swarm. Select the tab with the usual `session` field. The
`neighbourhoods` result includes `preferences`, `exchange` and saved `avoid` IDs.
The local `ranking` counters accumulate for the Swarm runtime across preference
edits. See [the comparison fixture](../../tests/Swarm/control/README.md#neighbour-repair-comparison).
For example, send this local request to replace the current preferences.

```json
{"method":"set_neighbourhoods","preferences":{
  "roles":[{"name":"nearby","count":5,"prefer":["proximity","responsiveness"]},
           {"name":"relay","count":2,"prefer":["capacity","reliability"]}],
  "prefer":[], "proximity":{}
}}
```

A Device can supply the same preferences as the `neighbourhoods` entry in
its runtime settings, using binary keys and strings (see system.device.config).
Each Swarm starts from that default. Runtime edits apply to that Swarm until
it stops. An empty object disables ranking and restores the startup
`spare_exchange` switch. Invalid edits leave the current policy intact.

* Up to eight named roles, each with a count of 1–8. Names are unique.
  `prefer` in a role lists qualities in priority order. Responsiveness uses
  recent reply time and reliability uses recent reply fraction. Capacity
  and required capabilities are unknown for ordinary spare IDs. They
  contribute no evidence until supplied. A role with unmet `requires` cannot
  claim that candidate, who remains eligible as an ordinary neighbour.
* Top-level `prefer` lists up to 30 distinct full Device IDs in priority
  order. `proximity` maps up to 64 IDs to nonnegative integer distance
  bands, smaller first. Use uppercase hex. Bands are local inputs. No GPS
  lookup, location publication or extra probes occur.
* To observe proximity without ranking joins or repairs, use
  `{"observe_proximity":{"<full Device ID>":0,"<another ID>":2}}` alone
  as preferences. Use the same distance bands as `proximity`. Each
  `neighbourhoods` read returns `observation` with a candidate count and
  either a null proposal or `from`, `to`, `old_band` and `new_band`. This
  local calculation neither probes nor replaces peers. The `choices` list
  contains up to three strictly closer alternatives in preference order,
  including the first proposal. Each would replace the same incumbent. It excludes the
  outside link. For a settled full neighbourhood the view also gives free
  `slots`, `busy`, eligible non-neighbours in the supplied map (`eligible`)
  and the subset improving on a replaceable neighbour (`better`). These
  are local estimates. They reserve no capacity and cannot identify providers.
* For initial joins only, supply `"formation_only": true` in startup
  neighbourhood preferences alongside roles, preferred IDs or distance
  bands. Only the first eligible Reception list is ranked, before any
  neighbours or attempts. At target seven with at least three candidates
  this selects three roots. Otherwise it selects one. All other contacts
  retain their relative order. This option leaves the separate spare exchange
  switch alone and cannot be combined with `recommend: true`.
* Other nonempty preferences enable the existing spare exchange. On repair only,
  try up to two eligible spares. Explicit preferences precede role ranking
  among healthy candidates. Deferred peers remain available as a last resort.
  Ties keep random order unless recommendations are enabled. No forced connections,
  replacement of live neighbours or changes to playback.
* Add `"recommend": true` to the neighbourhood preferences to tailor outgoing
  samples and break repair ties. The sender favours healthy live peers and
  avoids repeating IDs recently exchanged with this neighbour when possible.
  Only the first ID in a recent sample gets a tie break. Older senders may
  choose it randomly. No preferences, scores or new messages go on the wire.
  Removing the option clears exchange history.
* `forget_device` and `avoid_device` with `avoid: true` close the path and
  remember the Device ID locally for this Swarm. This survives rejoining
  and restarting a persistent Device. `avoid_device` with `avoid: false`
  restores eligibility. Forgetting the saved Swarm clears its list.
  Avoidance applies to both directions even with ranking off. It leaves
  indirect messaging, the separate Exclude command and Swarm bans unchanged.
  Snapshots expose `avoided_neighbours` locally.


The [application description](../ba_device.app.src) supplies
`runtime_children` to [the Device supervisor](swarm_device_sup.erl) and
[the Session supervisor](session/swarm_session_runtime_sup.erl). Each list
is inserted at a named point in startup order. A failure restarts that child
and later children in the same supervisor. On leave, [swarm_join](session/swarm_join.erl)
announces departure, stops the configured `stop_before_runtime` children
while their dependencies still run, then closes the Session runtime, flushes
gossip and resets Reception. Existing registered names stay stable.

The layout and the renames still to come are in [the code layout](../../docs/BUILDING.md#where-things-live).

In Automatic, each listener gossips recent delay measurements. The shared
Response time starts at 1,500 ms. An optional policy outside the core, such as
AVOIN's, works out the target from them; without one the setting stays where it
is. The core measures, elects the writing Device and carries the setting.
Passing a numeric `offset_ms` to `offset` pins that delay. Passing `"automatic"`
restarts adjustment at 1,500 ms after a fixed setting. The mode travels with signed Session
settings. See [timing](../../docs/DESIGN.md).

Compile with `rebar3 compile` and run the EUnit checks with `rebar3 eunit`,
both from the repository root; see [builds](../../docs/BUILDING.md). Use private persistent `BA_STATE_DIR` and
`BA_IDENTITY_SEED` for a stable Device. Never print or share identity seeds.

`beamaudio:start()` starts the Device and restores saved Session participation.
An empty state starts idle. `beamaudio:start(#{session => Command})` also accepts
a local `create_session` or `join_session` Device API command at startup.
Tests can use `beamaudio:start_clean(Directory)` before starting a Device in
the VM. It creates a new directory and identity and starts idle. The test owns
the directory and its cleanup.
`swarm_join:create/3`, `join/1` and `leave/0` control participation; `swarm_session:ban/2` and
`forget/1` act on another Device. Membership provides
`request_privilege/1`, `grant_privilege/2`, `take_privilege/2` and invitations. Applications use `device_api`;
frontends submit commands and display snapshots, without owning policy.

`swarm_chat_command:submit/1` offers locally typed slash commands to the
`chat_commands` provider. Ordinary messages and unrecognized commands retain
their original text. Received chat never enters command dispatch.
[`ba_chat_command`](../Apps/bridge/ba_chat_command.erl) handles BEAM Audio
commands locally, including keeping private `/ai` prompts out of gossip. An application
installs [its own provider](../../docs/EXTENDING.md) on top.

`swarm_config_request` owns the existing `config_request:` and `config_result:`
topics, the one-hour lifetime, recent request IDs, receiver approval and
replies. The `config_policy` provider
[`ba_config_request`](../Audio/playback/ba_config_request.erl) checks sender
privileges on submission, validates settings and results, describes changes
and applies them after consent. A deferred change returns `pending`.
The volume handler calls `swarm_config_request:report/3` when it finishes.

Standalone Swarm handles [built-in commands](api/swarm_device_api.erl)
and readiness without loading Device or Audio. Use `device:start/1` when
the application needs additional command providers.

[The Device API](../Device/device_api.erl) combines Swarm commands with
the `device_apis` list in the application configuration. Each provider declares
`commands/0` and handles its own names in `command/2`. The bridge and CLI use
`methods/1` for caller permissions. The dispatcher attaches the application
snapshot and echoes the request ID. A provider can return `{ack, Map}` when
the UI receives the actual state through a subscription.

Swarm handles membership, rights, discovery, network changes and shared
request handling. [BEAM Audio](../Apps/bridge/ba_audio_api.erl) owns
audio controls, combined graphs, calibration, consent for application
capabilities, monitoring and readiness. [Maintenance](../Apps/bridge/ba_maintenance_api.erl)
provides the owner-only measurement and test commands.

`swarm_measurements:request(Request, Provider)` uses the provider's `names/0`
to select sources and `value/1` to sample each one independently.
[`swarm_measurement_sources`](monitoring/swarm_measurement_sources.erl)
offers gossip transport counters and BEAM runtime statistics. The Device API
selects [`ba_measurement_sources`](../Audio/playback/reports/ba_measurement_sources.erl)
through `measurement_sources` in the application configuration. It adds
published audio counters and playback clock status. Inspect consent, timing
and storage stay in Swarm. See [runtime measurements](../Apps/cli/README.md#runtime-measurements).

`swarm_device_state:network/0` reads local membership, connection state,
privileges and gossip activity without asking peers for audio capabilities.
This is a local view including saved contacts. Remote inspection uses its own
allowlist. `swarm_device_summary` summarizes join history and extracts network
fields from a graph row. The `device_state` provider
[`ba_device_state`](../Audio/playback/ba_device_state.erl) configures the
platform and assembles the combined snapshot for callers of
`swarm_device_state:application_snapshot/0`. BEAM Audio adds playback,
ratings, volume and the application-specific capability fields.

`swarm_inspection:ask/2,3` reads this Device or another. Swarm handles join
history, the network portion of the state view and log chunk bounds.
`swarm_reads` delivers signed requests and reassembles private replies.
The `private_reads` provider implements its Erlang behaviour. BEAM Audio's
[`ba_inspection`](../Audio/playback/reports/ba_inspection.erl) checks consent
for local and remote reads, validates application data and restricts log files.
Plain capabilities remain public within an authorized Session. See the
[CLI usage guide](../Apps/cli/README.md#inspect-consent-and-log-downloads).

Use [indirect discovery and group reads](../../docs/SWARM.md#indirect-discovery-and-group-reads)
to negotiate with Devices reached through neighbours and read a frozen
group. Protocol selection is built into Swarm. The application still handles
its own reads and permissions.

`swarm:ask(devices, Options)` needs no audio handler. The label uses the
scope's published instance ID when available, otherwise the Device ID.
`swarm_monitor` collects peer rows and network counters. The `session_reports`
provider implements the `swarm_collection` and `swarm_monitor` behaviours.
BEAM Audio's [`ba_monitor`](../Audio/playback/reports/ba_monitor.erl)
assembles the combined view, adds timing and meters and handles graph reports.

Contracts and local consent gate Workers independently of admission. Shared
clock targets remain in Erlang; native hosts process and transport audio. Reception provides
connection authentication, live mailbox lookup and bounded opaque routing.

Read [design](../../docs/DESIGN.md),
[protocol details](../../docs/PROTOCOLS.md),
[audio and time](../../docs/DESIGN.md) and [current limits](../../docs/PROGRESS.md).

## Local Device handles

The [host](swarm_devices.erl) configures the VM once at launch. Embedded
applications can start the optional shared supervisor with `start_link/0`
without changing the VM logger, bind address or trace callbacks. See
[VM and Device lifetime](../../docs/DEVICE.md#vm-and-device-lifetime).
Each Device
runs the same settings, local graph, permission, saved Session, join history
and collection workers, Session trees and Reception supervisor. The usual app and CLI keep their default Device.

```erlang
{ok, Host} = swarm_devices:start_link(),
{ok, A} = swarm_device:start(#{name => <<"A">>}),
{ok, B} = swarm_device:start(#{name => <<"B">>}),
false = swarm_device:id(A) =:= swarm_device:id(B),
#{device := IdA} = swarm_device:request(A, #{<<"method">> => <<"snapshot">>}),
IdA = swarm_device:id(A),
ok = swarm_device:run(A, fun() -> swarm_settings:put(marker, first) end),
missing = swarm_device:run(B, fun() -> swarm_settings:get(marker, missing) end),
ok = swarm_device:stop(A),
ok = swarm_device:stop(B),
ok = gen_server:stop(Host).
```

Names are unique within the host. Without a `root`, a Device is temporary.
Pass a dedicated directory as `root` to restore identity and settings by
name. Each name gets a hex-encoded subdirectory. A handle identifies one
running instance and expires on stop. Only use a storage root in one VM.

`swarm_device:run/2` selects a Device in the calling process and restores
the previous context on return or exception. Use the scoped spawn helpers
in `swarm_session_scope` to pass that context to a child. Ordinary Erlang
`spawn` does not inherit it. Use `swarm_device:request/2` for local Device API
commands. Session IDs are local to each Device. Sessions on one Device
share its Reception connection per URL and its TURN credentials. The host
provides networking only. The [shared CLI host](../Apps/cli/README.md#shared-vm-tests) supplies
inspection and reporting providers. Two silent Devices have joined through
local Reception and exchanged requests over loopback. Hardware stays with
the default Device. All processes in this VM share its trust boundary.

## Parallel web Sessions

Session means an invitation/gossip namespace, not an independent service.
The Device's local tab/router process owns temporary request, restore and
close jobs using links and monitors. Results are handled by that same owner;
its shutdown cancels jobs, and closed scopes reject late results.

`swarm_sessions:request/1` accepts `list_sessions`, `new_session`, `close_session`,
and the existing Device API commands with an optional `session` field. Replies
include `session_id` and `sessions`. Omitting the field targets the first open
Session. Native hosts continue to use the default single-Session API.

Additional Session trees share identity, Session memory and Reception sockets, with
separate membership, clock, chat and media state. Closed Owner Sessions can be
reopened with their invitation. The open-tab manifest restores after shutdown.

`forget_saved_session` removes this Device's saved Session entry, return link and
cached privilege policy. An ID-only marker prevents observations or old return
records from restoring it. Explicitly using its invitation remembers it again.
Leave keeps privileges; Forget discards the local copy. Other Devices retain
their own policies and may supply privileges on a later Join; the creator's
inherent privileges follow from the invitation and its unchanged Device key.

After compiling the core at repository root, run the focused disposable test:
`python3 tests/Swarm/control/parallel-sessions-integration.py`. It starts a local Reception
service from its existing build; it never loads app keys.

Device permissions are shared across Sessions. Current configuration restores
configured grants; admission/history must not silently grant local resources.
See [consent and its limits](../../docs/DESIGN.md#77-device-consent) and the
[OTP ownership review](../../docs/OTP_OWNERSHIP.md).

## Problem Watch

Run `beamaudio call device --devicename NAME --request '{"method":"problem_watch","reports_per_s":20}'`
every five seconds while interested. The first result may be empty.
Each read returns up to 60 recent Devices. The Watch expires after 20 seconds
without renewal. Each Device with Inspect allowed gets a staggered opportunity
every five seconds. Quiet Devices start at 5% probability (maximum 25%).
Devices taking a closer look start at 100%. At renewal the collector
targets at most half the budget for quiet replies, cutting them further
if problem replies need the space. Only problem traffic exceeding the
entire budget triggers a cut in its own probability. These odds affect
future sends. Arrivals still share one first-come, first-served limit. The limit (1–50, default 20) caps accepted reports
per second locally. Excess arrivals count as dropped. It cannot cap traffic
in transit. This is a sample, with no expectation of a reply from any Device.
