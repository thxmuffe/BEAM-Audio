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
and it does not say who is missing.

## Negotiated neighbours

```erlang
Neighbours = swarm:neighbours(swarm:current()),
Players = swarm_group:protocol(Neighbours, <<"/beamaudio/calibration/player">>, [1]),
Resolved = swarm_group:resolve(Players, 500),
Frozen = swarm_group:snapshot(Resolved),
Ids = swarm_group:members(Frozen).
```

Only resolution sends traffic. In production handle an `{error, Reason}` before
taking the snapshot. Each connected neighbour receives one signed
[offer](protocols/neighbour.cddl). The Device's `protocols` component lists
provider modules whose local `protocols/0` returns a map from name to versions.
Standalone Swarm defaults to an empty list. No provider names travel.
The responder chooses the highest common version or zero. Only a matching
neighbour, request ID, protocol and offered version (or zero) count.
Offers and replies expire after five seconds and are never forwarded or retained.

Resolution waits for all replies or the specified 1–5000 ms timer. At most
16 queries run per swarm. Closed paths drop out during resolution. Silence
leaves a peer in `unanswered/1`. Only positive selections appear in the sorted
member list. `selection(Frozen, Id)` returns a version, 0, `unknown` or `absent`.
An unfiltered `snapshot(Neighbours)` uses only local state and reports `member`.
Snapshots are ordinary Erlang values. They freeze identities, grant no rights
and require no cleanup. Resolve again for a new round.

## Group delivery

```erlang
swarm_gossip:groups(Owner,#{Id => MemberIds}),  % replaces the owner's groups
swarm_gossip:promise(Topic,#{<<"group">> => Id,...}).
```

A topic of kind `group_promise` reaches only the group's members. Each member
passes a new record on to its neighbours in the group, and refuses one from or
by anyone else. The group knows nothing about its use; a calibration round is one.
Each member declares the group itself.

Every 10 s a member tells one member neighbour the fingerprints of the records
it holds, and that neighbour asks for those it lacks, so a lost datagram, a late
member and a restart are made good. Calibration results use this.

Limits: the members must be connected to each other through member-to-member
links. A large group converges slowly, one neighbour at a time.

## Indirect discovery and group reads

```erlang
Remote = swarm:indirect(swarm:current()),
Sensors = swarm_group:protocol(Remote, <<"/example/temperature">>, [1]),
Group = swarm_group:snapshot(swarm_group:resolve(Sensors, 1500)),
Results = swarm_group:read(Group, #{<<"read">> => <<"temperature">>}, 2000).
%% #{DeviceId => {ok, 4}, OtherId => {error, timeout}}
```

This example assumes the application registers the sensor protocol and a
`private_reads` provider that understands the temperature read at both ends.
Swarm handles the version question itself. The application owns the meaning,
permissions and validation of the follow-up read.

If A received a signed message from C through neighbour B, A can ask C which
version it supports. B forwards the signed request. Only C's signed reply
can select a version. The [wire fields](protocols/neighbour.cddl) reuse the
[peer read](SWARM-READ.md) and its temporary return hops. A relay needs to
understand the protocol read, but needs no sensor software.

Resolution probes up to 16 indirect IDs learned via currently connected
neighbours. It takes the first matching entries in local table order. Repeating
a query may select the same IDs. Direct neighbours have their own selector.
This cannot enumerate a swarm or find a silent Device without a learned route.
A broken route or older relay can leave an ID unanswered. Discovery stops
at a missing hop without flooding or asking Reception. Zero means refusal.
No answer counts as support unless it selects an offered version.

`read/3` returns one result per frozen member. It runs up to 16 reads at once
with a shared time budget (1–5000 ms). Ordinary application reads retain
their normal fallback routing and approval checks. The snapshot can outlive
a path and does not guarantee delivery.

The remaining examples describe the target API, including continuous discovery.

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

## Neighbour health

In a Session scope, call `swarm_neighbour_health:get(Peer)` for a local ETS
snapshot. `heard_ms_ago` is the age of the last recorded neighbour contact.
`status` describes the latest direct protocol negotiation outcome
(`answered`, `timeout` or `unknown`). A refusal is an answer.
With recent evidence the snapshot includes `sample_ms_ago`, counts of
`replies` and `timeouts`, and the most recent successful response duration
`last_reply_ms` (unknown if none). It covers at most eight outcomes under
60 seconds old. Closing the neighbour clears its history.

Timing includes local queues, remote processing and transport. A timeout
depends on the caller's deadline. No background probes run, so a connected
neighbour may have unknown responsiveness. Never infer overload from silence.

## Peer observations and ranking

```erlang
Snapshot = swarm_group:snapshot(swarm:neighbours(swarm:current())),
Rows = swarm_peer_metrics:sample(Snapshot),
Ordered = swarm_topology:rank(Rows, fun swarm_topology:defer/1).
```

Sampling uses the snapshot's Device and swarm scope. Each selected member
gets one row, even if its path has since closed. For a single ID in the
current scope use `swarm_peer_metrics:get(Peer)`. Rows include the neighbour
health fields above, `peer`, advertised `availability` and control `route`
(local, direct, server or unknown). `availability_ms_ago` measures time since
local receipt of a new rating revision. `route_ms_ago` measures time since
local acceptance of the route classification. Missing evidence has age
`unknown`. Ages use local monotonic time and refer to sampling time. Resample
a frozen group to update them. Reading the local tables sends no traffic.

Ranking sorts by ascending key and keeps ties in input order. The example
puts deferred peers last without removing them. Audio adds its own locality
and subscription failure preferences.

### Evidence decay and freshness

Phase 2b borrows exponential decay from [GossipSub scoring](https://github.com/libp2p/specs/blob/master/pubsub/gossipsub/gossipsub-v1.1.md).
The following are initial Swarm settings. Each kind of evidence ages independently.

* `miss_ages_ms` covers consecutive negotiation timeouts since the last reply,
  within the eight-outcome, 60-second history. Each contributes
  `0.5 ^ (age_ms / 30000)`. A sum of at least 1.5 defers a peer. Two simultaneous
  misses fade below the threshold after about 12.5 seconds. Any reply,
  including a protocol refusal, clears this streak. Raw counts remain available.
* A busy rating defers a peer for 30 seconds from receipt. A newer non-busy
  rating clears that reason immediately. Duplicates and unrelated messages
  do not renew it. Ratings are sent on change, so a persistently busy peer
  may be retried. Its local admission rules still apply.
* A local route earns preference for 60 seconds after observation. Old or
  undated hints are neutral. Raw observations stay visible in the metrics.

The decision is evaluated on demand. No decay timers, new probes or wire
fields are required. Expiry alone neither disconnects a peer nor changes a
playing input.

## Admission under load

`swarm_load:busy/0` reads local Session state without waiting for gossip.
Every three seconds Swarm samples its gossip timer and longest lane mailbox.
The existing rating thresholds apply. A delay of 500 ms in the last five
samples, an overdue sample of at least 500 ms after sampling starts, or
1,000 queued messages at the last sample marks the Session busy. Audio uses
the same measurements for its advertised rating. Before sampling starts,
admission follows normal capacity rules.

While busy, decline new incoming neighbours with `full` and skip introduction
callbacks. Preserve existing slots, crossed requests, restoration and outgoing
search. Skip new transit requests without storing a return hop. The sender
uses its ordinary timeout and retry. Local requests, replies and ordinary
gossip still flow. Audio declines new listener slots and feed searches with
`capacity` where applicable, including queued listeners when reconsidered.
Existing listener slots can still renegotiate. No wire changes.

## Failed link setup

After a failed setup the Session's direct path owner skips new probes and
callbacks for that peer for 1–2 seconds. A setup arriving from that peer is
taken at once: it is there now, and its own wait limits how often it offers.
Each failure
doubles the window up to 30–60 seconds, with a fresh random delay in its
upper half. Existing discovery drives the next attempt, so actual waits
can be longer. No extra retry timers or changes to search deadlines.

Connection success clears the peer's streak. A local network change clears
all streaks. Losing a working link allows immediate repair. Keep at most
256 peer entries and disregard failures older than ten minutes.

## Per-neighbour limits

Limits apply to the immediate sender in one Session, including traffic it
forwards for other Devices. Initial settings for local evaluation follow.

| Work | Sustained rate | Burst or occupancy |
| --- | ---: | ---: |
| Direct control datagrams, before opening the seal | 800/s | 400 |
| Signed requests, collection questions and graph Watch renewals combined | 16/s | 32 |
| Incoming reports and repairs | Existing scheduler | 800 of 1,600 slots per queue |

Token buckets refill with monotonic time. The direct link drops excess
packets before sending them to gossip. Path status counts these in both
`received` and `limited`. Reception bypasses this first limit. The queue
and signed request checks still apply. The scheduler counts either refusal
in `dropped`. Answers use the datagram and queue budgets only. Queue slots
return on dequeue, including expiry. Request buckets clear on path close,
with at most 64 tracked senders and fully replenished entries reusable.

There is no new retry or wire response. A lost block can leave a report
incomplete. A busy relay can spend its allowance on behalf of many authors.
The queues remain FIFO within each class. Native media is outside these limits.

## Adaptive routing

A neighbour is less preferred while [fresh evidence](#evidence-decay-and-freshness)
indicates overload or repeated timeouts.
Silence alone carries no penalty. For routed reads, Swarm can use the previous
learned hop if still connected. The alternate is eligible for 60 seconds
after displacement. A 256-slot cache bounds the additional memory. A collision
can evict a fallback. Direct destinations and reply paths retain priority.

The link backend supplies a locality hint. ExICE uses selected host pairs
sharing a private or link-local IPv4 /24 or a nonzero-leading IPv6 /64.
This is a heuristic about the control path. VPNs and different media paths
can make it misleading. Unknown locality is normal. Other transports can
supply an equivalent hint without implementing ICE.

Audio ranks confirmed providers by recent refusal or setup timeout, then
health and locality. A sole route stays eligible. With the stream routing
optimizer enabled, five seconds of preference can trigger a brief parallel
stream on the held standby. Promotion requires 16 consecutive timely wins
in 250 ms from native duplicate observations. After 1.5 seconds the evidence
window closes and the next feed tick holds an unsuccessful standby again.
Trials are spaced at least 30 seconds apart per feed. Confirmed stalls retain
the existing immediate recovery path. If the route switched to delivers
nothing for 300 ms either, both providers are treated as gone: the standby is
dropped, earlier feed confirmations are forgotten and every other neighbour is
asked again, so only a Device that answers now is picked.
