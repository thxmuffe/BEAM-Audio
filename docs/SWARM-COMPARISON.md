# Swarm alternatives and baseline

The first question is whether exchanging spare contacts helps a Device recover
after losing a neighbour. Keep transport, application messages, membership
rights and admission rules constant. Change one mechanism per experiment.

## What could change

| Boundary | Current behaviour | Alternative and decision |
|---|---|---|
| Discovery and admission | Reception supplies initial contacts. Introductions diversify the first join. The policy remembers eight contacts and the owner remembers 64 encounters. A new search starts with a Reception lookup. | [HyParView](https://joaoleitao.org/pdf/HyParView.pdf) periodically exchanges samples of active and spare contacts. Try a bounded spare list in the [policy](../src/Swarm/session/swarm_neighbour_policy.erl). Keep Reception available for bootstrap and partitions. |
| Control links | [swarm_link](../src/Swarm/network/swarm_link.erl) wraps [ExICE](https://github.com/elixir-webrtc/ex_ice). Reception carries signalling. | [Iroh](https://docs.rs/iroh/latest/iroh/) can start via a relay and upgrade to direct QUIC. Try an OTP-supervised Rust port for desktop control traffic. Measure the extra boundary, identity binding, mobility and [relay hosting](https://docs.iroh.computer/add-a-relay) costs. |
| Broadcast | Per-author eager and lazy trees, fingerprint repair, retained records and inventory reconciliation | [iroh-gossip](https://github.com/n0-computer/iroh-gossip) combines HyParView and Plumtree. Compare delivery separately from state convergence. Its protocol-only interface is experimental. Keep [GossipSub](https://github.com/libp2p/specs/blob/master/pubsub/gossipsub/gossipsub-v1.1.md) as a reference for mesh maintenance. |
| Addressed reads | Signed requests with bounded temporary return hops | Compare the cost of opening an Iroh connection for occasional reads with reuse of existing relays. Keep request deadlines, identity checks and consent. |
| Application services | Negotiated groups, protocol selection, stream discovery, native media | Keep these contracts. ALPN selects a connection protocol. A Device still needs to advertise roles and authorize each operation. |

The HyParView paper reports recovery after 90% failures in as few as four
membership rounds in simulation. Our proposed 1,000 to 10 transition removes
99%. Even a uniformly sampled set of 30 distinct spare contacts would have
about a 76% chance of containing no other survivor. The probability is
C(990,30) / C(999,30) for one surviving Device. Keep a way to reconnect
isolated groups. A spare ID can save a lookup while still needing Reception
for ICE signalling.

## Comparison plan

1. **5a.** Capture the existing implementation with the [local checks](../tests/Swarm/control/README.md#neighbour-baseline).
2. **5b.** Prototype spare exchange in isolation. Start with 30 spares,
   preserve the configured neighbour target and enforce bans and exclusions.
   Count exchange bytes, successful promotions and stale probes.
3. **5c.** Compare current and experimental policies with identical departure
   schedules. Test one lost link, a partition and 1,000 → 10 → 1,000 silent
   Devices. Count Reception lookups separately from signalling messages.
4. **5d–e.** Compare ExICE and Iroh with the same neighbour decisions. Record
   time to first usable connection, direct upgrade, relay bytes, reconnection
   and packet loss during network changes. Include mobile packaging work.
5. **5f.** Compare iroh-gossip with Swarm broadcast over equivalent links.
   Include steady and changing publishers, slow peers and late joiners.
6. **5g.** Audit every topic's audience, retention and greeting cost.
   Each Device should receive only what it needs for its current work.

Keep the existing implementation as control. Repeat paired runs, record build,
hardware, seed, target and deadlines. Report missing results alongside p50,
p95 and p99. Distinguish first neighbour, target reached, graph settlement,
correct state and first usable audio. Compare memory, CPU and bytes per Device
under the same infrastructure budget. Require clear maintenance benefits and
measured large-scale gains before adopting a dependency. See the
[reuse criteria](PROTOCOL-ARCHITECTURE.md#how-to-decide-whether-to-reuse-a-library).

## 5a measurements

One Mac, 24 GiB RAM, build 0.779 (ec2dade+), shared VM, 100 silent Devices
plus Monitor, local Reception and time service, loopback ICE requested.
The load fixture sets target **four**. The normal target is seven, which
activates a different initial search. Keep these profiles separate.

| Metric | Joined observation | Settled observation |
|---|---:|---:|
| Reports | 101/101 | 101/101 |
| Reached four neighbours | 99/101 | 101/101 |
| Cumulative gossip envelopes sent | 9,111 | 13,605 |
| Cumulative gossip bytes sent | 3,519,189 | 6,045,979 |
| Cumulative send errors | 537 | 544 |

| Time from local join start, all 101 attempts | p50 | p95 | p99 | max |
|---|---:|---:|---:|---:|
| Two neighbours | 30 ms | 1,244 ms | 2,031 ms | 3,011 ms |
| Four neighbours | 263 ms | 3,018 ms | 6,014 ms | 6,019 ms |

CLI stages took 4.2 s to start Devices, 5.7 s to check joined, 5.3 s for
Watch and 2.5 s to check settled. Sequential checks include observation time.
The settled median was eight neighbours, including incoming admissions.
The graph also contains provisional and server paths. Its 586 edges are
not a count of admitted pairs. Counters include monitoring and asynchronous
sampling. Send errors do not measure lost application messages.

### Single-loss replay

Six of seven admitted peers remain. Reception lists previously failed contacts
before one fresh contact. Each unsuccessful probe consumes one simulated
one-second tick. Reception, the good link and admission take zero simulated
time. All eight cases used one lookup.

| Previously failed contacts | Negative clock, probes / wait | Positive clock, probes / wait |
|---:|---:|---:|
| 0 | 1 / 0 s | 1 / 0 s |
| 1 | 2 / 1 s | 1 / 0 s |
| 3 | 4 / 3 s | 1 / 0 s |
| 7 | 8 / 7 s | 1 / 0 s |

Before the fix, the same relative expiry produced different orders. In `queue_order/3`,
the old default expiry zero for an unknown peer lay in the future when BEAM
monotonic time is negative. Fresh contacts were grouped with failed contacts.

## 5a control after correcting failed contact order

An unknown contact now defaults to an expiry of Now. All eight replay cases
took one lookup, one probe and zero virtual waiting time. The unit test covers
negative, zero and positive clock values, including expiry at exactly Now.

One repeat on the same Mac with the same fixture and isolated runtime home,
build 0.781 (7fcb9e4+). All 101 participants reported and reached the target.
The builds include different CLI revisions. No HyParView changes were present.

| Settled snapshot | Original | Corrected |
|---|---:|---:|
| Two neighbours p50 / p95 / p99, ms | 30 / 1,244 / 2,031 | 22 / 2,041 / 4,022 |
| Four neighbours p50 / p95 / p99, ms | 263 / 3,018 / 6,014 | 150 / 5,034 / 25,031 |
| Four neighbours max, ms | 6,019 | 25,054 |
| Gossip envelopes sent | 13,605 | 25,833 |
| Gossip bytes sent | 6,045,979 | 13,274,088 |
| Send errors | 544 | 565 |

CLI stages took 3.2 s, 22.1 s, 6.3 s and 2.4 s respectively. The longer
observation window affects cumulative traffic. Three Devices took 23–25 s
to reach four neighbours. The 20 s search window and 5 s initial backoff
are worth checking against per-search traces. These snapshots cannot show
which retries occurred. One run per build cannot attribute either the faster
median or slower tail to the fix. Keep the corrected policy as control.

These are initial observations. Live churn, Reception load, first-neighbour
latency, request percentiles, WAN behaviour and playback remain unmeasured.

### Tracing the slow joins

Two isolated 100-Device repeats used a temporary instrumented copy of
`swarm_neighbours`. The first reached four neighbours in at most 5,046 ms.
The second reproduced a 26,040 ms join. Relative to the start of its search
(8 ms after join start), the slow Device did the following.

| Elapsed | Event |
|---|---|
| 0–19,037 ms | Tried all eight Reception contacts, then revisited the first three. Multiple reachable peers replied `full`. |
| 20,028 ms | Search ended with three neighbours. Scheduled 5,000 ms backoff. |
| 25,029 ms | Second search started. Reception supplied eight contacts a millisecond later. |
| 26,031–26,032 ms | First contact replied `full`. Another candidate accepted and became the fourth neighbour. |

The policy makes one lookup per search and cycles its named contacts.
A `full` reply releases the request slot but does not refresh the list.
The failed-contact fix addresses unreachable peers. A full peer is reachable.
A policy replay confirmed immediate retry after expiry with zero neighbours
and a tried contact, versus 5 s with one to three neighbours on first expiry.

The original 25,031 and 25,054 ms attempts had three and two neighbours in
the joined snapshot. Both fit the reproduced timeline. The 23,033 ms
attempt had one neighbour at 20,045 ms and two at 22,049 ms. It could have
received incoming admissions during backoff or retried immediately from
zero. Original snapshots lack direction and search events, so the exact
path cannot be recovered.

Next experiment: when candidates are exhausted, try a bounded refresh of
distinct contacts before cycling through full peers. Keep the existing
deadline as a ceiling. Compare lookup cost, repeat probes and time to target.
