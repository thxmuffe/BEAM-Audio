# Two overlays, one Device

Phase 1 inventory against BEAM-Audio `e42ac3dc`, updated for phase 2b.
Observation and ranking are implemented. Later changes are proposals. The current [wire protocol](PROTOCOLS.md) and
[Swarm API](SWARM.md) remain in force. See the [phase order](PLAN.md#architectural-renewal).

**Decision proposed:** keep a resilient control network across the swarm.
Let each publication choose its own media distribution paths. Reuse the
same discovery, peer observations and admission mechanisms. Let the consumer
decide what makes a candidate useful.

## What happens today

Consider a broadcaster A, relays B and C, and listener L.

```text
Swarm links            A — B — L          plus B — C
                       A — C — L

One publication        A → B → L          playing
                       A → C ⇢ L          held backup on the last hop
```

A Device can hold several roles. A Swarm link is a control relationship.
An audio input is a separate native media connection for a publication.
The two can use different network paths. A connected neighbour need not
provide audio. A provider can be a relay several hops from the origin.

### Control overlay

| Responsibility | Current implementation | Keep or revisit |
| --- | --- | --- |
| Identity, rights, consent and extensions | [Device](../src/Device/device.erl), [rights](../src/Device/device_rights.erl), [consent](../src/Device/device_consent.erl) | Device owns permissions and capabilities. A preferred peer gets no additional authority. |
| Bootstrap and repair | [Neighbours](../src/Swarm/session/swarm_neighbours.erl), [policy](../src/Swarm/session/swarm_neighbour_policy.erl), [outside link](../src/Swarm/session/swarm_outside_link.erl), [optional spares](../src/Swarm/session/swarm_spares.erl) | Keep Reception, introductions, bounded search and diversity. Separate sampling from ranking. |
| Control transport | [Direct path](../src/Swarm/network/swarm_direct_path.erl) owns links. [swarm_link](../src/Swarm/network/swarm_link.erl) understands ExICE. | Keep identity and setup policy outside a replacement transport. Locality is a hint from a selected control pair. |
| Observation and overload | [Health](../src/Swarm/session/swarm_neighbour_health.erl), [load](../src/Swarm/session/swarm_load.erl), [rate limits](../src/Swarm/network/swarm_rate_limit.erl) | Peer metrics reads evidence. Topology owns the shared deferral rule. Audio ranks its providers. |
| Delivery | [Per-author eager/lazy trees](../src/Swarm/session/gossip/swarm_gossip_tree.erl), [repair](../src/Swarm/session/gossip/swarm_gossip_river.erl), [addressed requests](../src/Swarm/session/gossip/swarm_gossip_send.erl) | Preserve signed records, bounded return hops and alternate learned routes. Topic delivery and peer membership are different decisions. |
| Groups | [swarm](../src/Swarm/session/requests/swarm.erl) and [swarm_group](../src/Swarm/session/requests/swarm_group.erl) | Direct negotiation and indirect protocol reads already exist. Indirect discovery samples up to 16 known identities. Neither implies complete coverage. |

### Audio overlay

1. [Audio worker](../src/Audio/io/ba_audio_worker.erl) reconciles consent,
   offers and contracts. It keeps at most 32 wanted contracts including local
   publication, subscription, bridged streams and forwarding. Forwarding
   competes for remaining slots. A [Bridge](../src/Audio/streams/ba_stream_bridge.erl)
   republishes across Sessions subject to Reach. This is separate from an
   ordinary relay inside one swarm.
2. [Stream routing](../src/Audio/streams/ba_stream_routing.erl) asks for a
   publication identified by origin, source key and incarnation. Swarm's
   [search planner](../src/Swarm/session/requests/swarm_route_search.erl)
   paces sends, bounds forwarding and suppresses duplicate searches. Audio
   still drives the planner and interprets [seek and feed](../src/Audio/streams/ba_stream_gossip.erl).
3. A search can travel beyond L's neighbours. Each relay advertises its own
   usable feed. L's `confirmed_for/3` filters to current neighbours and
   `prune_inputs/5` removes inputs outside that set. Learning about A through B
   does not let L take a direct stream from A. Changing just the filter
   would leave contracts, lifecycle and signalling inconsistent.
4. [Builder](../src/Audio/streams/ba_stream_builder.erl) admits up to 16
   provider slots. It handles listen/stream negotiation, retries and worker
   lifecycle. Its source is local or a fresh subscription. [Payload](../src/Audio/streams/ba_stream_payload.erl)
   connects Erlang to native media. Control uses addressed signed messages.
   Processing a send locally does not prove delivery.
5. An ordinary subscription has up to two upstreams. Recent refusals and
   setup failures, health and locality affect selection. [Route state](../src/Audio/streams/ba_stream_route.erl)
   can trial a preferred standby while the primary plays. The [optimizer](../src/Audio/streams/ba_stream_routing_optimizer.erl)
   requires 16 consecutive timely wins within 250 ms. A confirmed stall
   follows a separate recovery path. The [native engine](../src/Audio/native/audio_engine/README.md)
   owns packet handling, repair, timing, mixing and playback.

**Two different bounds matter.** Relay search forwards to at most four
candidates per step while depth is below four. A [feed path](../src/Audio/streams/ba_stream_format.erl)
carries at most eight distinct IDs including the origin and provider.
Neither number is a swarm population limit. Both constrain possible routes.
Any longer path representation needs a compatibility and datagram-size review.

## What to borrow

The first three studies follow the same research programme. The remaining
designs are comparisons, not claims of direct ancestry.

| Source | Mechanism | Decision for BEAM-Audio |
| --- | --- | --- |
| [Narada, 2000](https://www.cs.cmu.edu/~dragnet/15744/papers/esm.pdf) | Maintain a mesh, then derive distribution trees per source by distance-vector routing. Participants track the whole group. | Keep the distinction between connectivity and distribution. Reject mandatory full membership and per-destination tables at every Device. |
| [Conferencing experiments, 2001](https://www.cs.cmu.edu/~narada/Sigcomm2001/paper.pdf) | Combine passive measurements and selective probes, considering throughput and latency together. | Reuse native observations first. Extra traffic needs a budget, especially on a busy uplink. |
| [Deployed End System Multicast, 2004, section 3](https://www.usenix.org/legacy/event/usenix04/tech/general/full_papers/chu/chu.pdf) | Receivers probe a sample, reject saturated and downstream parents, compare upstream performance and the last link, and adapt switching after churn. | Closest match to our stream builder. Separate the decision to investigate from the decision to switch. Keep immediate stall recovery. Use playback deadlines instead of copying video bitrate thresholds. |
| [NICE](https://www.cs.umd.edu/users/suman/pubs/sigcomm02.pdf) | Hierarchical clusters organize a large multicast group. | Consider for proxy summaries. Avoid requiring a global hierarchy for ordinary playback. |
| [SplitStream](https://www.microsoft.com/en-us/research/wp-content/uploads/2003/10/SplitStream_high-bandwidth_multicast_in.pdf) | Spread forwarding across trees carrying different stripes. | Prefer independent upstreams where feasible. Striping would change native recovery and deadlines. Defer it. |
| [IETF PPSPP, RFC 7574](https://www.rfc-editor.org/rfc/rfc7574.html) | Exchange chunk availability and requests, with live discard windows. | Reference for bounded repair. Keep continuous native streams and existing repair as control. |

**Example.** L hears B on the home network. B receives most originals just
before the beat. C is farther away but gets originals much earlier. The
control path to B cannot settle the choice. Compare delivery at L against
the same publication deadline. If B and C both rely on relay D, either can
survive failure of the last hop but neither protects against losing D.
The current path lists already expose shared intermediate IDs. Exclude the
common origin when comparing them. Different IDs do not prove independent
physical networks.

## Proposed interfaces for review

Use ordinary Erlang values and existing owners. No new VM, process per
group, global registry, protocol ID or library dependency is proposed.

### 1. Observe once, rank per use

Phase 2b adds [evidence decay](SWARM.md#evidence-decay-and-freshness) to the phase 2a interface. The application supplies a local ranking function.

```erlang
Swarm = swarm:current(),
Snapshot = swarm_group:snapshot(swarm:neighbours(Swarm)),
Rows = swarm_peer_metrics:sample(Snapshot),
Ordered = swarm_topology:rank(Rows, fun my_service:rank/1).
```

* `sample/1` returns one row per selected Device, scoped by the snapshot.
  Read published local evidence only. No probes or waiting for peer replies.
  Keep observed contact age, negotiation outcomes, control locality and
  advertised availability separate. Include age or `unknown` for each source.
  Negotiation time includes queues and processing. It is not a network RTT.
* `rank/2` is a stable local sort by ascending key. It performs no I/O,
  excludes nobody and changes no membership. Preserve input order on ties.
  Audio must preserve its existing origin-first tie order. A frozen group
  freezes identities and negotiated versions, not health, consent or reachability.
* Keep the current rating wire representation. Extract generic availability
  decoding behind a Swarm interface. Audio owns playback delay. Silence,
  missing ratings and refusals of unsupported protocols are distinct.
  No universal score. Preserve the existing read fallback when only one
  usable hop exists.

### 2. Discover without admitting

Keep `swarm_group:protocol/3`, `resolve/2`, `snapshot/1`, `members/1`,
`unanswered/1` and `selection/2`. For example, this uses today's calibration
player vocabulary to ask a bounded indirect sample about support.

```erlang
Selector = swarm_group:protocol(swarm:indirect(Swarm),
                                <<"/beamaudio/calibration/player">>, [1]),
case swarm_group:resolve(Selector, 500) of
    {error, Reason} -> {error, Reason};
    Group -> swarm_group:snapshot(Group)
end.
```

Discovery does not start calibration. The [current controller adapter](../src/Audio/calibration/ba_calibration.erl)
uses neighbours, and the round protocol remains neighbour-only. A protocol
match does not establish a contract or authorize a command.

For a publication, discovery needs fresh application evidence. Keep
`swarm_route_search` as a pure planner for now. Swarm owns deduplication,
fanout, pacing, path validation and search cancellation. Audio supplies the
opaque publication key, eligible peer IDs and interpretation of replies.
The existing host drives timers and sends. A caller should ultimately get
bounded candidates and a completion reason without driving traversal itself.
Defer a new public search API until a second caller demonstrates what is common.

### 3. Decide per publication, execute through the existing builder

Proposed internal Audio calls, with explicit inputs for replay.

```erlang
Eligible = ba_stream_routing:eligible(Publication, Confirmations, Context),
Decision = ba_stream_route:choose(Current, Eligible, Evidence, NowMs).
```

| Input or result | Contract |
| --- | --- |
| Publication | Origin, source key and incarnation in the current swarm. A restarted publication invalidates earlier evidence. |
| Eligible | Ordered candidates with provider ID and confirmed path. Enforce exclusions, contracts, freshness, loop checks and capacity before ranking. Keep the neighbour requirement in the control. |
| Evidence | Per-peer control observations plus per-input native observations, admission failures and observation age. Keep missing values explicit. No arbitrary callbacks from the wire. |
| Decision | `{keep, Reason}`, `{open, Role, Peer, Reason}`, `{trial, Peer, Reason}` or `{promote, Peer, Reason}`. The host rechecks the publication and attempt before applying it. |
| Execution | Existing host, builder, route state and payload adapter retain timers, workers, retries, native inputs and flow commands. New decisions must not bypass the existing stall and hold/resume state machines. |

First reproduce the control. Then compare backup paths only among eligible
choices of comparable delivery quality. Prefer fewer shared upstream relays.
A busy report may justify investigating another feed. Only actual delivery
or a confirmed failure justifies changing playback. If every path overlaps,
keep a usable backup. Shared deadlines make a late packet equally late
regardless of how short its final link was.

Do not infer per-provider delivery from whole-stream freshness. A trial
temporarily adds a second stream. Check available capacity, cancellation,
lost hold messages and application load before widening trials. If upstream
quality is later advertised, define a bounded, versioned summary with units,
age, incarnation and missing-value semantics. Existing peers must keep working.

## Decisions and order of work

1. **Phase 2a implemented.** The observation adapter and stable ranking
   preserve the existing read and provider decisions in focused replay tests.
2. Keep the [current control and alternate implementations](SWARM-COMPARISON.md).
   Follow the [application-defined neighbourhood plan](NEIGHBOURHOODS.md).
   Use [T-Man](https://www.cs.unibo.it/~babaoglu/courses/cas06-07/papers/pdf/tman.pdf)
   for ranking, [Vicinity](https://www.distributed-systems.net/my-data/papers/2007c.cpe.pdf)
   for recommendations and [X-BOT](https://asc.di.fct.unl.pt/~jleitao/pdf/X-BOT.pdf)
   for coordinated replacement. Protect outside links and in-use providers.
   Keep [GossipSub scoring](https://github.com/libp2p/specs/blob/master/pubsub/gossipsub/gossipsub-v1.1.md)
   specific to delivery responsibilities. Compare before importing a runtime.
3. **Indirect media is a separate decision.** Initially promote an indirect
   candidate to an ordinary admitted neighbour before offering a stream.
   This reuses the control but consumes a neighbour slot. Before allowing
   media-only relationships, define independent consent, admission, control
   reachability, revocation and cleanup. An indirect read alone is insufficient.
4. For validation, replay the same candidates and failure traces. Then use
   a local broadcast with one impaired relay and a healthy independent path.
   Compare missing and late frames, switch time, changes per minute, setup
   load and extra bytes during trials. Include a shared upstream failure,
   a quiet source and a sole viable provider. Hold transport and membership
   fixed. A complete Monitor graph cannot establish playback continuity.

No dependency, wire change, benchmark result or deployment is implied by this proposal.
