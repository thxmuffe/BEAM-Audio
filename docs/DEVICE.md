# Device architecture and interface

Design notes for the [renewal plan](PLAN.md#device-extraction). The [local Device API](../src/Device/README.md) is the first extraction. For application extensions see
[Building on BEAM Audio](EXTENDING.md).

## What is a Device?

A Device is an autonomous participant with an identity, local state and
authority to use resources. It can participate in several swarms. A peer is
another participant as seen through a network connection. A single Device
can have several connections, lose all of them and still exist. A VM hosts
one or more Devices. A physical output is a resource a Device may control.

Swarm should let an application exchange messages without adopting our
Device model. Device should let an application add behaviour without
implementing networking, persistence or a second command dispatcher.
An audio Session uses a swarm. Existing Session identifiers remain valid.

## Interface and examples

The [first local API](../src/Device/README.md) implements `start/1`, `stop/1`,
`describe/1`, `install/2` and `invoke/4` using existing OTP command providers. A component
can read a published graph or ask a worker. It owns its state and decides
how to access hardware. Descriptions expose operations, never storage details.

For example, inside a running AVOIN Device with its API installed and an
authorized Session selected, this local owner call **starts a real round**.

```erlang
device:invoke(default, avoin_calibration_api, solfeggio, #{}).
```

The controller chooses the participants today. The following examples are
**proposals**, not available calls.

### Composition

```erlang
{ok, Device} = device:start(#{
    name => <<"Living room">>,
    components => beamaudio:components() ++
                  [avoin_calibration, avoin_assistant, avoin_speaker_layout]
}).
```

One computer can play, capture, relay, monitor, process audio and take part
in calibration, concurrently or at different times. Changing a responsibility
should not require a new identity, new Device or different VM.

A component is installed code. A capability describes a service it can
provide. A protocol defines the messages peers can exchange to use it.
A responsibility is work it is doing now. A right is a promise within one
membership. Consent is local permission. A licence is a product entitlement.
None of these follows automatically from another.

### Properties, actions and events

```erlang
%% Proposed optional metadata for the existing provider.
describe() ->
    #{id => refrigeration,
      protocols => [<<"/refrigeration/control/1">>],
      properties => #{temperature => #{access => read, unit => celsius},
                      target_temperature => #{access => read_write,
                                              right => operate}},
      actions => #{defrost => #{right => operate}},
      events => [temperature_alarm]}.
```

```erlang
device:get(Fridge, refrigeration, temperature),
device:set(Fridge, refrigeration, target_temperature, 5.0),
device:get(Device, audio, level),
device:set(Device, audio, volume, 0.8).
```

Keep one source of command descriptions. Derive help and discovery from it
where possible. A component may use ordinary supervised workers or none.
Expose stable protocol identifiers to peers, keeping module names local.
A protocol may serve many actions. Negotiate compatible versions on the
relevant connection and ask for details only when needed. Deliver events
to interested subscribers. Never replicate the full catalogue by default.

### Calibration and delegated work

```erlang
Candidates = swarm:neighbours(Swarm),
%% Alternatively select swarm:region(Swarm, left_surround).
Eligible = swarm:select(Candidates, {supports, <<"/audio/calibration/1">>}),
Participants = swarm:freeze(Eligible),
avoin_calibration:calibrate(Device, Participants).
```

The controller includes the initiating Device when appropriate. Freeze a
version of the selected identities for this round. A later neighbour change
does not enlist a new participant. A frozen group guarantees neither presence
nor consent. Check consent when acting and report missing replies at the
deadline. Release the immutable value when the round finishes.

A licensed controller could offer orchestration while present. Peers could
request a round through that service and execute their own local operations.
If the controller leaves, stop offering new rounds through it. Keep the
algorithm on the controller. Recipients can retain any instructions they
receive. Remote invocation does not transfer a licence, install code, grant
rights or bypass consent. Defer transferable entitlements and mobile code.

### Settings

Keep the existing `system.device.config` defaults and each Device's
`user.device.config` overrides. Product components can contribute settings
without rewriting defaults or sharing another Device's state. Distinguish
persisted settings from the startup choice of providers.

## Where the responsibilities live today

Paths below are relative to [src](../src/). The last column is a proposal.

| Concern | Current implementation | Target owner |
|---|---|---|
| Host and lifetime | Apps/ba_app, Swarm/swarm_devices, swarm_device_sup, swarm_device | Host provides shared OTP services. Device owns its supervision tree and handle. |
| Identity and state | Swarm/base/swarm_device_scope, base/protocol/swarm_authentication, base/configuration/swarm_settings | Device selects persistent identity and storage. Swarm authenticates messages with the supplied identity. |
| Membership | Swarm/session/swarm_join, swarm_session, swarm_saved_sessions | Device remembers where to return and what it promises there. Swarm handles admission, connections and recovery. |
| Messaging | Swarm/network, session/gossip, session/requests/swarm and swarm_reads | Swarm owns routing, delivery, expiry and replies. The consuming component interprets its payload. |
| Commands and state | Device/device_api, Swarm/api/swarm_device_api, device/swarm_device_state, Audio/playback/ba_device_state | Device assembles providers. Swarm supplies the network view. Audio supplies playback state. |
| Rights | Device/device_rights, Swarm/session/requests/swarm_privileges, swarm_session | Device owns per-membership rights, requests and answers. Swarm transports their signed records. Audio declares on_air. |
| Local consent | Device/device_consent, Audio/io/ba_audio_policy, Swarm/base/configuration/swarm_device_config | Device owns approval, expiry and revocation. Audio maps playback, recording and calibration to resources. |
| Media policy | Audio/streams/ba_session_policy, ba_response_setting, ba_delay_watch | Audio owns response time, broadcast and silence rules and their messages. Preserve existing wire topics. |
| Hardware | Audio/engine, Audio/native, Audio/playback | A provider owns its hardware. Audio keeps all media in native code. Device supervises the provider and mediates access. |
| Presentation | Apps/cli, Apps/bridge and product UI | Apps expose the supported operations to each caller. A product supplies its own commands and help. |

Moving files alone would leave dependencies in callbacks, configuration
keys, command descriptions and wire vocabulary. The earlier dependency
check measures module calls. It cannot establish these boundaries.

## VM and Device lifetime

[swarm_devices](../src/Swarm/swarm_devices.erl) owns VM setup. Both CLI
modes configure the bind address and logger after loading dependencies.
Only the default application installs the trace callbacks and the VM stall
monitor. Application shutdown clears its callbacks. Starting an embedded
host with `swarm_devices:start_link/0` leaves those settings alone.

[swarm_device_sup](../src/Swarm/swarm_device_sup.erl) supplies the ordered
workers for one Device. The host supplies the process groups. The default
root keeps its registered name `swarm_device_sup` and one OTP
`rest_for_one` chain. Settings start before the permission and publication
groups, then the graph and its dependants. The stall monitor follows the
Session supervisor. A monitor failure therefore leaves earlier workers
running. Shutdown runs in reverse order, including dynamically added children.

The `swarm` OTP application starts the shared root `swarm_devices` with
one `swarm_devices_pg`. The shared CLI adds VM workers before its temporary
Device supervisors. In a default launch `ba_device` owns the audio worker
in its original restart order. Stopping `ba_device` leaves `swarm` running. Stopping one Device leaves its siblings
alone. Losing the registry stops the dependent Devices and invalidates their
handles. After the registry restarts the caller may start fresh Devices.
Neither root owns the other.

## Two startup paths

1. [ba_app](../src/Apps/ba_app.erl) starts the default Device.
   [swarm_device_sup](../src/Swarm/swarm_device_sup.erl) reads the
   [application configuration](../src/ba_device.app.src). The Device starts
   its audio worker after Reception. Each joined Session gets additional
   workers through [swarm_session_runtime_sup](../src/Swarm/session/swarm_session_runtime_sup.erl).
2. [swarm_device:start/1](../src/Swarm/swarm_device.erl) starts a supervised
   child with an empty override map. The shared CLI instead calls
   [start_in/3](../src/Apps/cli/ba_cli_shared.erl) with the silent Audio configuration. The supervisor merges them into
   [network defaults](../src/Swarm/swarm_devices.erl).
3. Both paths validate the selected providers against the same built-in
   command table. Both start configured workers after Reception, followed
   by each provider's optional `children/0` in order, before starting
   Sessions. OTP supervises these workers with the Device. The host owns
   shared process groups. Session-level workers keep their existing order.
4. [Component lookup](../src/Swarm/base/configuration/swarm_settings.erl)
   uses application settings for the default Device and a supervisor-owned
   ETS index for each scoped Device. A scoped Device never inherits audio
   workers from the application environment. Late command registration
   updates only the target's provider list. It does not rebuild the tree.

## An extension in practice

AVOIN registers a Device API provider and Chat handler at application startup.
Its solfeggio command checks membership and calls
[ba_calibration:request/1](../src/Audio/calibration/ba_calibration.erl).
The installed controller starts a round and chooses whether to apply the
result. A participant can still play or go silent without the controller.
Installing it also handles Sessions that were already open.

A successful start acknowledges a request. Read
`device:invoke(default, ba_audio_api, calibration_results, #{})` and compare
the Session round ID with the previous one. The applied round ID separately
identifies the correction in force. In a simulated room, one recording
Device heard both outputs of a plain BEAM Audio participant. That participant
reported empty arrivals and kept its delay. With no reciprocal measurements
the starter also kept its delay. Adding a second recording Device let both
recorders apply the same new round. The plain Device still only played.

Command registration is per Device. Full Audio hosting still has limits.
`device:start/1` adds providers to the network defaults. Both
`swarm_device_state` and `ba_audio_api` declare `readiness`, so the Audio
application selects its provider in place of the network one. Also,
`ba_calibration:install/1` sets the controller in the application environment
and `ba_audio_device` registers a VM-wide name. The mixed playback test
used separate VMs.

This exposes three different questions a developer needs answered.

- **Can this Device participate?** Its installed resources and protocols decide.
- **Can it initiate a round?** A controller and a command provider are required.
- **May it act now?** Membership, the caller, local consent and current state decide.

A Session-wide right is never a substitute for local microphone consent.
The invitation remains the admission boundary. A signature identifies the
author of a promise. Other Devices do not verify entitlement. Preserve the
rights held on return and the existing distinction between leave, kick and ban.
Do not turn Device-wide configuration into Device-wide rights across swarms.

## What to borrow

| Reference | Useful idea | Limit in this project |
|---|---|---|
| [W3C WoT Thing Description 1.1](https://www.w3.org/TR/wot-thing-description11/) | Describe properties, actions and events separately from their protocol bindings. | Reuse existing command metadata first. A read such as a log query need not be a property. No new JSON-LD requirement. |
| [Matter Device Data Model](https://developers.home.google.com/matter/primer/device-data-model) | Endpoints distinguish instances. Clusters group related attributes, commands and events. Client and server roles differ. | A speaker can participate without initiating. Keep individual outputs addressable without making each a network peer. |
| [OCF Core, resource discovery](https://openconnectivity.org/specs/OCF_Core_Specification.pdf) | Discover resources by type and interface, then address individual instances. | Query a relevant peer for detail. Avoid distributing every Device's full description across a swarm. |
| [Multistream-select](https://github.com/multiformats/multistream-select) | Agree on a mutually supported protocol before using it. | Protocol support does not imply consent. Never add a handshake per gossip message or audio packet. |
| [OTP supervisors](https://www.erlang.org/doc/system/sup_princ.html) and [application configuration](https://www.erlang.org/doc/apps/kernel/application.html) | Use normal child specs and explicit startup arguments for each instance. | Application environment is shared within a VM. Keep per-Device choices scoped and preserve restart and shutdown order. |

For a refrigerator, temperature is a property, changing the setpoint is
an action, and a door alarm is an event. Two compartments can expose the
same capability with distinct local identifiers. The driver enforces safe
limits even if a remote peer promises it has operating rights. The first
example should only read simulated temperature, requiring no real hardware.

These are design references. No performance comparison or interoperability
claim follows from the similarity of the models.

## Command dispatch

The [Device API](../src/Device/device_api.erl) combines the built-in
[Swarm commands](../src/Swarm/api/swarm_device_api.erl) with current
providers, checks name collisions and supplies the permitted methods for
each caller. Apps check the caller before submitting a request. The Session
owner selects the tab and calls the configured handler. Device resolves
the wire name against the current tables, so late registrations take effect
without restarting Sessions. Only declared names can invoke a handler.

The default application, hosted Devices and shared CLI select `device_api`.
Bare `swarm_device:start/1` uses the fixed Swarm handler and readiness check.
Both handlers share response formatting, snapshots and request IDs.
The CLI and wire method names are unchanged.

The [enum declarations](../src/Device/README.md#enum-parameters) supply
choices for discovery, generated help and request conversion. Startup
validation uses the selected resource policy before the Device has a scope.
Dispatch resolves the current Device's choices before calling its provider.

## Membership rights and local consent

[Device rights](../src/Device/device_rights.erl) handles requests, grants,
revocation, declines and bans in the selected membership. The invitation
boundary and promise model are unchanged. Swarm retains the serialized
membership state, saved rights, wish and answer records, and return logic.
A relay validates the existing wire vocabulary independently of which
rights it can use. An unsupported wish gets no automatic ruling.

[Device consent](../src/Device/device_consent.erl) provides local policies,
answers, automation, presets and history commands across memberships.
The existing settings owner still serializes changes, publishes tokens and
waits for resource users to acknowledge revocation. Bare Swarm keeps its
inspection checks without loading Device or Audio.

[Audio policy](../src/Audio/io/ba_audio_policy.erl) extends the resource
definitions with on-air requests, broadcast revocation, playback control,
speaker, microphone, DSP and calibration. Both the default application and
silent shared CLI use it. A plain Device starts with grant and ban rights
when creating a swarm. An Audio creator also starts with on_air. An audio
right does not grant recording consent. Microphone publication still does
not require on_air. The stream host checks publication independently.

## Audio as a Device application

The first command provider [ba_audio_api](../src/Apps/bridge/ba_audio_api.erl)
supplies the Device worker through `children/0`. Session workers still start
at the ordered boundaries in [ba_device.app.src](../src/ba_device.app.src).
The shared CLI uses `silent_components/0` for inspection, Session settings
and alarms without opening hardware or running the playback controller.

[ba_session_policy](../src/Audio/streams/ba_session_policy.erl) handles
response time and emergency silence in the existing Session process. It
also owns their gossip topics. Swarm signs, stores and delivers records.
Audio chooses the response writer and checks revisions before adjustment.
The delay Watch now lives in Audio. Swarm transports folded summaries.

Audio decides whether a newly active Session follows a broadcast in another
Session of the same Device. Each Session still requires its own on-air
right. The join process replaces the affected consent token before
notifying subscribers. Tokens stay local. The membership view reports held
rights and contacts, and Audio interprets the on-air right.

Standalone Swarm uses [swarm_session_policy](../src/Swarm/session/swarm_session_policy.erl)
with no application operations or initial consent. The rights vocabulary
on the wire remains compatible.

## Next extraction

The supervised refrigerator example is deferred while we separate
[Swarm components](PLAN.md#replaceable-swarm-components).
