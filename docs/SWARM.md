# Swarm Erlang interface

Swarm lets cooperating peers find one another, exchange information and request work.
BEAM Audio uses those operations to deliver synchronized audio. AVOIN supplies the
product experience. See [architecture and ownership](PROTOCOL-ARCHITECTURE.md)
and the [extraction plan](PLAN.md#extracting-swarm).

The [first implemented peer read](SWARM-READ.md) uses `current/0`, `peer/2`,
`peer_id/1`, `request/3` and `reply/2` with the existing read protocol. The
receiving adapter creates the opaque handle with `reply_handle/1`.

The whole swarm can be asked too. Each Device heard gives one reply event when the
collection ends, and a final event says how it ended:

```erlang
{ok, Ref} = swarm:request(swarm:current(), devices, #{idle_ms => 2000, timeout_ms => 10000}),
%% {swarm, Ref, {reply, Peer, #{name := Name}}} ..., then {swarm, Ref, {done, ok}}
{ok, Replies} = swarm:await(Ref).   % or wait for all of them
%% swarm:ask(devices, Options) does both for the current swarm.
```

The questions are those of the existing collection: `devices`, `monitor` and
`monitor_graph`. The connection graph, Monitor, Device list and Session report use this call. A result can be partial,
and it does not say who is missing. The examples below describe the target API.
Join and other groups remain proposals.

## One addressing model

| Value | Meaning |
|---|---|
| Swarm | The entire network identified by an invitation. A local handle selects which swarm to use. |
| Peer | One Device participating in that swarm. As a destination it is a group of one. |
| Group | A selection of peers in one swarm, such as neighbours or speakers in an area. |
| Snapshot | A fixed selection of peer identities, independent of later changes in eligibility or reachability. |

A Session is an audio activity using a swarm. Closing an audio activity and leaving
the network are distinct concepts. Preserve existing user-visible behaviour during
extraction. A whole-swarm destination never requires enumerating every peer.

### Join and offer services

```erlang
{ok, Swarm} = swarm:join(Invitation),
swarm:offer(Swarm, speaker, #{version => 1, channels => 2}),
swarm:offer(Swarm, calibration, #{version => 1, methods => [sweep]}).
```

Joining establishes local participation. Reachability, compatible peers and live
playback are separate observations. Offer only relevant capabilities. A peer can
support a protocol without being selected or permitted to perform a particular action.

### Describe and combine groups

```erlang
Neighbours = swarm:neighbours(Swarm),
Speakers = swarm_group:protocol(Swarm, speaker),
NearbySpeakers = swarm_group:intersection([Neighbours, Speakers]),

Left = swarm_group:area(Swarm, left_surround),
Right = swarm_group:area(Swarm, right_surround),
Surround = swarm_group:union([Left, Right]),
OtherSpeakers = swarm_group:difference(Speakers, Surround).
```

Neighbours express network adjacency. For physical proximity use
`swarm_group:near(Swarm, Position, Radius)` in an agreed coordinate frame.
Area names and capability fields are supplied by the application. Combining
destinations from different swarms is an error.

A group expression is an immutable Erlang value. Its matching peers can change.
Constructing one should neither traverse the network nor start a process.
A one-shot operation evaluates the selection for that operation. A subscription
follows changes. Neither requires distributing a roster to the entire swarm.

### Publish to any destination

```erlang
Speaker = swarm:peer(Swarm, DeviceId),
swarm:publish(Swarm, volume, 65),
swarm:publish(Speaker, volume, 65),
swarm:publish(Left, volume, 65),
swarm:publish(Neighbours, observation, #{latency_ms => 12}).
```

These illustrate alternative scopes. The audio protocol must define how scoped
volume settings interact before implementing them. Swarm handles delivery,
signatures, expiry and repair according to the topic definition. Application
handlers decide what a value means. Publishing does not confirm execution.

### Find and monitor audio providers

```erlang
Providers = swarm_group:protocol(Swarm, audio_relay),
Query = #{source => SourceId, order_by => latency, limit => 3},
{ok, Search} = swarm:find(Providers, Query#{timeout => 1000}),
{ok, Watch} = swarm:subscribe(Providers, Query).
```

The proposed asynchronous interface sends results to the initiating process.
A search can finish with partial results. A watch remains active until cancelled
or its owner exits. A controller can use the first suitable provider immediately.

```erlang
handle_info({swarm, Ref, {available, Peer, Properties}},
            #{watch := Ref} = State) ->
    {noreply, consider_provider(Peer, Properties, State)}.
```

Other example events are `{found, Peer, Properties}` and `{done, timeout}`
for a search, and `{changed, Peer, Properties}` and `{unavailable, Peer}` for
a watch. Each uses the same `{swarm, Ref, Event}` envelope.

```erlang
swarm:connect(Peer, #{protocol => audio_relay}),
swarm:request(Peer, audio_relay, #{action => listen, source => SourceId}),
swarm:cancel(Watch).
```

Connection means usable communication for the requested role. The stream builder
chooses primary and standby providers using whole-path measurements. Native media
connections and all audio packets remain in the C++ engine.

### Freeze a calibration group

```erlang
Candidates = swarm_group:intersection([
    swarm_group:protocol(Swarm, calibration),
    swarm_group:area(Swarm, left_surround)
]),
Participants = swarm_group:snapshot(Candidates),
{ok, Prepare} = swarm:request(Participants, calibration,
                             #{action => prepare, round => RoundId}).
```

The proposed `snapshot/1` freezes an already resolved local view. It must not
silently perform an unbounded distributed search. If discovery is needed, run
`find/2` first. The snapshot fixes membership only. Paths, availability and
permissions remain live. A snapshot of a discovered subset cannot prove coverage.

For a cinema with 20 assigned speakers, compare the snapshot identities against
the layout's expected set before preparing. If one is absent, report it.
During preparation count distinct replies by identity, including refusals.
A disconnected member remains in the snapshot. A new arrival waits for the
next round. Use the same snapshot for every stage.

```erlang
%% On a speaker, after checking permission and local readiness
swarm:reply(Request, #{round => RoundId, status => ready}).
```

```erlang
%% On the controller, only after all expected speakers are ready
swarm:request(Participants, calibration,
              #{action => start, round => RoundId, at => StartTime}).
```

The controller receives `{swarm, Prepare, {reply, Peer, Result}}`.
The responder sees an opaque request handle. No caller records intermediate
hops. Repeated delivery of a start command must not repeat a sweep.

For small groups keep the immutable membership value in the round state.
Ordinary garbage collection releases it after the last reference disappears.
No mutable group copy or explicit discard operation is needed. A round ID
identifies an action, not the membership version. A portable snapshot ID and
distributed storage for very large sets are separate design decisions.

### Participate in two swarms

```erlang
{ok, Home} = swarm:join(HomeInvitation),
{ok, Concert} = swarm:join(ConcertInvitation),
swarm:offer(Home, speaker, SpeakerProperties),
swarm:offer(Concert, audio_relay, RelayProperties),
swarm:leave(Concert).
```

Home stays available. A shared connection must not leak membership, rights,
offers or subscriptions across swarms.

### Exercise the same interface without audio

```erlang
{ok, Warehouse} = swarm:join(Invitation),
swarm:offer(Warehouse, inventory_item,
            #{product => <<"Chair">>, location => {12, 4, 2}, status => ready}),
Trucks = swarm_group:protocol(Warehouse, transport),
swarm:request(Trucks, pickup, #{action => quote, destination => <<"Helsinki">>}).
```

Request quotes from the group. Dispatch only to the chosen peer, with an
application-level idempotency key and explicit acknowledgement.

## Before extending the interface

Agree on the exact success and error results, reference lifetime, timeouts,
cancellation, offer withdrawal, snapshot coverage and compatibility with older
peers. Keep the public Erlang names independent of wire IDs. A precise protocol
specification and examples in [CDDL](protocols/neighbour.cddl) let other
languages implement compatible peers without depending on Erlang terms.
