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

The traced policy made one lookup per search and cycled its named contacts.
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

### Bounded contact refresh

After exhausting a list with at least one probe, Swarm can now make one
additional Reception lookup. The same search ID, deadline and pending
requests survive. Previously untried contacts go first. If Reception is
unavailable or supplies nothing new, the search can reuse known peers.

The single-loss replay still used one lookup and one probe in all eight
cases. The new full-contact replay verified that a second lookup supplied
an untried candidate and admission completed under the original search ID.
Tests also covered expiry during refresh and fallback without a third lookup.

One isolated repeat used the same silent 100-Device fixture plus Monitor,
target four. All 101 reported. At the joined observation 100 had reached four.
At settlement all 101 had. CLI stages took 3.4, 9.0, 5.4 and 2.5 seconds.

| Settled snapshot | Corrected ordering | With refresh |
|---|---:|---:|
| Two neighbours p50 / p95 / p99, ms | 22 / 2,041 / 4,022 | 24 / 1,063 / 4,117 |
| Four neighbours p50 / p95 / p99, ms | 150 / 5,034 / 25,031 | 200 / 3,031 / 7,016 |
| Four neighbours max, ms | 25,054 | 14,028 |
| Gossip envelopes sent | 25,833 | 16,617 |
| Gossip bytes sent | 13,274,088 | 7,635,669 |
| Send errors | 565 | 557 |

No Device took 20 seconds to reach four. Earlier unmodified traces also
varied widely, so one run cannot establish a lasting improvement. The load
fixture does not count Reception lookups or identify which Devices refreshed.
Gossip totals cover different observation windows. Measure lookup cost and
repeat probes in paired runs before drawing conclusions about spare exchange.

## 5b experimental spare exchange

The control keeps the bounded Reception refresh from 5a. The experiment
adds [swarm_spares](../src/Swarm/session/swarm_spares.erl) to the same Session
owner. Enable it at startup with the runtime setting `spare_exchange => true`
or the [load fixture switch](../tests/Swarm/control/README.md#spare-exchange).
Use the same setting throughout the test swarm. An enabled sender does not
negotiate support. Disabled receivers discard incoming samples and send none.

* Each enabled Device independently picks a random connected neighbour after
  1–5,000 ms and every 10–15 s thereafter. It sends at most five IDs in a
  signed, addressed [sample](protocols/neighbour.cddl). Up to three come from
  other connected neighbours. Spares fill any remaining places. No reply is
  requested. This is a one-hop push variant inspired by HyParView, without
  the paper's random-walk shuffle.
* Only an admitted, connected neighbour can supply hints. Ignore self,
  active peers and blocked IDs. Keep up to 30 unique IDs in memory for
  two minutes from their last mention. Repeated mentions can renew a stale
  hint. A hint conveys no rights or evidence of liveness.
* The first search is unchanged. Subsequent searches sample up to two
  unexpired spares outside the failed-contact cooldown. The ordinary probe
  checks exclusions again and consumes the hint. A usable link still needs
  admission. If the target remains unmet, proceed to Reception within the
  original deadline. ICE signalling may use Reception even when a lookup
  was avoided. Trying stale contacts can add delay.
* `neighbour_search.spares` reports stored entries when enabled. The
  `spares` gossip counter counts received records. For 5c, measure actual
  lookups, signalling, admissions via spares and failed probes separately.
  Allow both groups the same warm-up before removing Devices.

## 5c paired local comparison

[Run the fixture](../tests/Swarm/control/README.md#paired-recovery-comparison)
with the control and the experimental policy in separate fresh Sessions.
Both use one Mac, local Reception and time service, loopback ICE, silent
shared-VM Devices, and target four. Population includes the Monitor.
Four 100-Device pairs alternated which policy ran first. At 1,000 Devices each
policy ran once, spares first, in separate invocations. Random identities,
topology, Reception samples and host scheduling vary.

After initial settlement, wait 30 seconds and check settlement again.
Stop the highest-numbered Devices in descending order until ten remain,
wait for settlement, then restart those Devices and wait again. This is
orderly departure. Survivors can start repairs during the shutdown. They
are the earliest arrivals, not a random sample. An abrupt partition or
simultaneous failures could give different results.

Settlement requires every expected Device to report, reach the neighbour
target, belong to one connected direct-link graph and have a synchronized
clock. Elapsed time includes CLI resizing and graph checks. The check can
take several seconds per round. It does not reveal the precise instant the
last replacement link came up.

Reception counts handled mailbox lookups and delivery requests separately.
Send requests can carry ICE signalling or other traffic, including attempts
that fail. Other operations include opening, closing and watching mailboxes.
The fixture counts calls, not Reception CPU time. Gossip bytes count sent
sealed envelopes, including measurement traffic. Shrink counts the survivors
only. Subsequent growth includes the restarted Devices from zero. Signed
spare sample sizes are measured at receivers and exclude envelope overhead.

### 5c results (2026-12-29)

Elapsed seconds, one value per run in the order they were made.

| Phase | Control | Spares |
|---|---|---|
| 100: join | 21.9, 21.9, 12.2, 31.8 | 12.0, 12.5, 25.3, 31.7 |
| 100 → 10 | 8.9, 5.8, 2.7, 5.8 | 5.8, 5.7, 5.8, 5.8 |
| 100 → 10, Reception lookups | 13, 4, 7, 8 | 2, 3, 0, 1 |
| 10 → 100 | 11.3, 14.7, **failed**, 31.3 | 31.1, 31.2, 18.0, 27.8 |
| 1,000: join | 97.2 | 101.7 |
| 1,000 → 10 | 14.9 (7 lookups) | 16.9 (4 lookups) |
| 10 → 1,000 | 112.3 | **failed** |

Spares save a few lookups while a swarm shrinks and none while it grows. No phase
was clearly faster. In the 30 s warm phase samples were about 0.15 MB of 1.6 to
1.9 MB of gossip at 100 Devices. The control stays the default.

Growing back failed once under each policy, so spares are not needed for the failure.
After two minutes the Monitor had 91 of 100 reports under control, and after three
minutes 1 of 1,000 with spares. The fixture saves only counts, so it is not known
which Devices were missing or whether they were split into separate groups. The next
section settles it.

### Why growing back can fail: the Session splits

The fixture now asks every Device directly for its neighbours when a phase fails. With
target 4 and no spares, the third shrink and regrowth of 100 Devices failed: one group
of 94 and one of 6, with no link between them. The six had 14 of the 15 possible links
among themselves, four or five each, were all idle, and had not changed 20 seconds later.

A Device stops searching once it has its target, and nothing checks that its group is
connected to the others. The likely way there, from the code: at target 4 a new Device
asks one contact, whose own neighbours then introduce themselves. When many start at
once, a small group can fill each other's places that way before any has a link outside.

| Target | 100-Device regrowths | Split or not complete |
|---|---:|---:|
| 4, control | 7 | 2 (one confirmed as a split) |
| 4, spares | 4 | 0 |
| 7, control | 20 | 0 |

The apps and the Azure lab use 7, which also starts from three separate contacts. None
in 20 does not rule it out: the true rate could still be around one in ten. The failed
1,000-Device run was not examined this way.

### The fix: one outside link (2026-12-29)

A Device with enough neighbours asks Reception once more, 5 to 15 s later, and links to
one contact it does not have yet (`swarm_outside_link.erl`). It keeps that link and looks
again only when it is lost or Reception returns after an outage. A small group whose
members each pick at random from the whole Session is very unlikely to pick only itself.
A Device already at twice its target skips this, as it could not accept the link.

| 100-Device regrowths | Before | With the outside link |
|---|---:|---:|
| Target 4, failed | 2 of 7 | 0 of 20 |
| Target 7, failed | 0 of 20 | 0 of 4 |
| Target 7, gossip sent per regrowth (median) | 13.5 MB | 13.7 MB |
| Target 7, Reception lookups per regrowth (median) | 92 | 160 |

If the failure rate were still 2 in 7, twenty good rounds would happen about once in 800.
Not tested: real networks, a Reception outage, two parts formed by a network failure, and
1,000 Devices.

### Repair with and without ranking

Nine fresh local Sessions, 100 → 10 → 100, target four, 30 s warm-up.
Use the [comparison command](../tests/Swarm/control/README.md#neighbour-repair-comparison)
with three rounds and reverse. Each mode ran once in each position.
The workload was fixed. Device identities, topology, timing and samples varied.
All 36 checks settled. No audio, WAN, abrupt partition or physical hints.

| Median per phase across three runs | Exchange off | Random | T-Man |
| --- | ---: | ---: | ---: |
| Join to settlement (s) | 18.82 | 18.84 | 15.61 |
| Warm gossip sent by 100 Devices (MB) | 1.80 | 1.99 | 2.08 |
| Shrink to settlement (s) | 2.72 | 5.77 | 5.75 |
| Last reported neighbour change after shrink began (s) | 0.50 | 3.55 | 2.97 |
| Shrink Reception lookups | 5 | 6 | 8 |
| Shrink Reception sends | 47 | 71 | 53 |
| Shrink gossip sent by survivors (kB) | 272 | 387 | 321 |
| Regrowth to settlement (s) | 18.04 | 14.64 | 14.86 |

Shrink settlement times in run order were 2.66, 2.72, 5.75 s off,
30.32, 5.74, 5.77 s random and 5.76, 5.75, 5.73 s ranked. Observation
rounds, background activity and monitoring affect times and byte counts.
Join timings cannot be attributed to ranking, which runs only on repair.

**What could ranking change?** For each ranked repair on the ten survivors,
compare the first two choices with the same shuffled pool before ranking.
There were 4, 2 and 2 decisions during shrink with 45, 16 and 21 candidate
appearances respectively. All eight lists had multiple options. Across 82
appearances (not necessarily distinct peers) there were zero recent health
observations, zero fresh ratings, zero deferrals and no supplied preferences
for particular IDs or distances. Neither first choice nor pair changed once.
The separate random and off runs bypass ranking. Their evidence was not sampled.

This follows from the information available. Spare exchange carries IDs.
[Negotiation](../src/Swarm/session/gossip/swarm_protocol.erl) samples current
links and forgets health on close. [Neighbour records](../src/Swarm/session/gossip/swarm_gossip_receive.erl)
including ratings are removed on disconnect. The spare list excludes active
neighbours. More scoring rules cannot distinguish these unknown contacts.

Keep exchange off by default. Try ranking with known local preferences, then
compare recipient-specific suggestions by peers with direct observations.
Check how often a suggestion changes an actual attempt and results in a
useful link. These trials do not establish which policy wins at scale.

## Recipient recommendations

Four rotated rounds of the [local comparison](../tests/Swarm/control/README.md)
with `--total 100 --keep 10 --warm 30 --rounds 4 --reverse`. Each mode ran
once in each position. All 64 phases settled. Shrink medians across four
fresh Sessions per mode, except the last column which sums counts.

| Mode | Last change s | Settlement s | Reception lookups | Reception sends | Survivor gossip bytes sent | Admissions / spare selections |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 3.02 | 5.78 | 8.5 | 56 | 335684 | — |
| Random | 2.90 | 5.76 | 6.5 | 65.5 | 361069 | 6 / 26 |
| Local ranking | 3.51 | 5.77 | 8.5 | 90.5 | 336064 | 3 / 39 |
| Recommendations | 2.99 | 5.76 | 5.5 | 42.5 | 304943 | 4 / 22 |

Among survivors, recipient history changed 40 of 181 outgoing samples before
shrink and 8 of 19 during shrink compared with sender ranking alone. A change
can be order only. Neither ranked mode saw first-hand evidence during shrink
(281 local and 143 recommendation candidate appearances). Nine appearances
had hints. Compared with the same shuffle, recommendations changed the first
choice 8 of 13 times and the first pair 7 times. Local ranking changed neither
in 20 decisions.

Admissions match selected IDs within a search and can include inbound links.
The modes encounter different candidates. Lower median traffic and Reception
counts warrant another look, but random exchange matched more admissions per
selection and recovery was similar. Keep recommendations off by default.
These silent loopback trials include monitoring and do not test playback,
geographic preferences, mixed versions or WAN performance.

## Initial formation

Two rotated rounds of `neighbour-comparison.py --formation --total 100 --target 7 --rounds 2`.
Fresh shared-VM loopback Sessions, local Reception, silent Devices, no spare
exchange. The experiment ranks by reliability then responsiveness without
supplied hints. Each row includes 99 joining Devices plus the monitor.
Full times are per-Device times to target. Settlement includes observation.

| Mode in run order | Full p50 ms | Full p95 ms | Settlement s | Lookups | Reception sends |
| --- | ---: | ---: | ---: | ---: | ---: |
| Control | 382 | 5013 | 16.601 | 153 | 3848 |
| Formation | 709 | 4220 | 16.417 | 161 | 3907 |
| Formation | 853 | 4024 | 16.845 | 165 | 3882 |
| Control | 751 | 5016 | 20.071 | 173 | 3962 |

All four settled. Of 198 ranked queues, 196 offered multiple choices.
Zero of 1,528 candidate appearances had known evidence. No ordered root
selection changed relative to its own control list. Timing variation cannot
establish a ranking benefit. The final fallback-order and expiry guards
were refined after compiling the trial build. Explicit preferences and
fallback order were checked separately in unit tests.

## Application proximity at join

Four matched pairs of silent loopback Sessions. Run the [comparison](../tests/Swarm/control/README.md)
with `--proximity --total 61 --target 7 --rounds 2` once with `--reverse`
and once without. Each pair reused numbered identities across fresh homes.
Five regions of twelve Devices were interleaved by launch number. The
ranker received ring distances to the other 59 numbered Devices. No
distance was supplied for the Monitor. No new Swarm messages or probes.

| Pair | Mode | Full p50 ms | Full p95 ms | Settlement s | Same / adjacent / distant mutual links | Devices with local peer |
| --- | --- | ---: | ---: | ---: | --- | ---: |
| 1 | Ranked | 334 | 3018 | 20.994 | — | — |
| 1 | Control | 257 | 4025 | 14.456 | — | — |
| 2 | Control | 266 | 3018 | 11.366 | — | — |
| 2 | Ranked | 313 | 3019 | 21.090 | — | — |
| 3 | Control | 283 | 6026 | 30.625 | 50 / 143 / 153 | 51 |
| 3 | Ranked | 234 | 5016 | 17.762 | 93 / 154 / 87 | 57 |
| 4 | Ranked | 264 | 10636 | 30.645 | 83 / 152 / 119 | 60 |
| 4 | Control | 190 | 5014 | 14.516 | 60 / 145 / 131 | 53 |

Discarded locality for pairs 1–2 because the transport graph also includes
relay paths. Pairs 3–4 count mutual membership from Device reports, excluding
the Monitor and one unilateral report per arm in pair 4. All four corrected
graphs connected all 60 numbered Devices. Same-region share rose from
110/682 (16.1%) to 176/688 (25.6%). Local coverage rose from 104/120 to
117/120 Device observations.

All eight Sessions settled. Ranking changed 223/240 ordered root selections.
Ranked joins were slower in three pairs by both median time to target and
settlement. Median settlement across four runs rose from 14.49 s to 21.04 s.
The sample is small and the slowest Devices varied widely. This measures
synthetic locality, not network latency savings or playback quality. Keep
the control. Next try one proximity-selected root and two ordinary roots
to limit concentration while retaining locality.

## One nearby root

Three rotated rounds of `neighbour-comparison.py --proximity --total 61
--target 7 --rounds 3 --reverse`. Each round reused numbered identities
across three fresh Sessions with the five regions above. The existing
proximity role with count one promotes one contact to the first branch
(two callback places). The other roots follow ordinary eligible order.
All nine Sessions settled and each mutual graph connected all 60 numbered
Devices without the Monitor.

| Policy | Local / adjacent / distant pairs | Local share | Devices with local peer | Full p50 / p95 ms | Settlement s |
| --- | --- | ---: | ---: | ---: | ---: |
| Ordinary | 199 / 374 / 418 | 20.1% | 170/180 | 227 / 4011 | 17.65 |
| One nearby | 199 / 404 / 416 | 19.5% | 164/180 | 177 / 3022 | 17.91 |
| Fully ranked | 236 / 451 / 325 | 23.3% | 169/180 | 176 / 7016 | 17.81 |

Counts pool the three trials per mode. Times are medians of the three
per-run statistics. Individual time to target excludes the Monitor. No
full times were missing. One nearby had a lower p50 than ordinary in
each round but did not retain the locality gain. Full ranking increased
local share in all three rounds. Its slowest joins warrant attention.
Three rounds on loopback cannot establish equivalent join speed. Keep
the default and avoid adding new formation policies on this evidence.

## Ongoing proximity observations

One silent loopback Session using `--observe --total 61 --target 7`.
Ordinary formation, spare exchange off, five fixed simulated regions.
All 60 numbered Devices formed one connected component without the Monitor.
At settlement 63 of 339 mutual links were within a region. The observer
made no changes and ran only on local diagnostic reads.

| Seconds after settlement | Proposals | Same pair at every sample so far | Same-region destinations | Unique targets | Peak demand |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0 | 52 | 52 | 36 | 25 | 6 |
| 10 | 52 | 52 | 36 | 25 | 6 |
| 20 through 60, every 10 s | 52 | 51 | 36 | 25 | 6 |

Each sample had 253 candidate appearances and 87 proposed bands of improvement
across 52 choices. With a maximum gain of two this means 35 two-band and
17 one-band improvements. Static locations and stable contact sets favour
persistence. Ties follow contact order, which can concentrate choices.
These are independent local suggestions. They cannot be added to the
mutual graph as realized gains. Candidate reachability, acceptance, capacity,
reverse preferences and in-use audio links were not tested.

## Reciprocal preferences and capacity

Repeated the ordinary join and seven local samples with `--observe --total
61 --target 7`. The previous 52 proposals were saved only as aggregates.
This fresh silent loopback Session produced 51 proposals at each sample.
Both ends benefit here if the new peer is strictly closer than at least
one located incumbent other than the outside link. The recipient may
evaluate an incoming offer even if it did not discover the sender itself.

| Seconds | Proposals | Distinct recipients | Both prefer | Receiver has room | Both have room and prefer |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0 | 51 | 23 | 51 | 4 | 3 |
| 10–60, every 10 s | 51 | 22 | 51 | 1 | 1 |

No two Devices chose each other first. At 60 seconds 48 exact proposals
had persisted throughout. The admission limit is twice the target (14),
including outstanding reservations. After competing requests consumed
available places, 50 of 51 could not fit at the recipient. Replay assumes
successful paths and uses numbered order with no credit for dropping links.
Readings are asynchronous. No admission, provider check or replacement
was attempted. Potential improvement describes the two endpoints only.
It says nothing about the old neighbours or connectivity after a swap.

## Second and third choices

One fresh [local observation run](../tests/Swarm/control/README.md) with
`--choices --total 61 --target 7`. Ordinary join, no spare exchange,
60 silent Devices in five simulated regions plus a Monitor. All 60 were
connected without the Monitor. Compare rank limits within each snapshot.
Each cell gives greedy pairs / maximum disjoint pairs, with free slots at
both ends and strict proximity improvement for both. No old link is freed.

| Seconds after settlement | First only | First two | First three |
| --- | ---: | ---: | ---: |
| 0 | 6 / 7 | 9 / 11 | 9 / 11 |
| 10 | 5 / 5 | 8 / 9 | 8 / 9 |
| 20 | 4 / 4 | 7 / 8 | 7 / 8 |
| 30, 40, 50, 60 | 4 / 4 | 6 / 7 | 7 / 7 |

At 60 seconds, 51 Devices had a first choice, 42 a second and 35 a third.
The 128 distinct beneficial candidate pairs left 15 with free slots at
both ends. Only seven could be chosen without sharing endpoints. Third
choices helped the greedy ordering reach the same ceiling already possible
with two. This does not imply the same pairs or equal distance gains.
These repeated samples are one Session. Different runs have different spare
capacity. No links were requested or replaced. The displaced neighbours,
transport success and playback consequences remain untested.

## Four-party swaps

One fresh `--choices --total 61 --target 7` run, seven snapshots from one
silent loopback Session, replayed offline with [the swap replay](../tests/Swarm/control/neighbour_swaps.py).
In an [X-BOT](https://asc.di.fct.unl.pt/~jleitao/pdf/X-BOT.pdf) swap
Device i trades neighbour o for a closer candidate c, c gives up its most
distant neighbour d, and d links to o. All four keep their number of links.
Both i and d must get strictly closer. Outside links of either end stay.

"One round" uses each Device in at most one change and only its three ranked
choices. "Repeated" continues over all known contacts until no move is left,
which is an upper bound. Ranges cover the seven snapshots. Local and distant
count mutual links within one region and between the farthest regions. Before
any change there were 336–355 links, 56–63 local and 149–157 distant.

| Replay | Changes, one round | Local after | Distant after | Changes, repeated | Local after | Distant after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Three choices, add links only | 9–11 | 58–66 | 149–157 | 17–21 | 61–68 | 149–157 |
| X-BOT, today's limit | 8–10 | 58–66 | 140–149 | 46–51 | 71–76 | 98–111 |
| X-BOT, one temporary extra link | 13 | 60–69 | 133–139 | 101–108 | 132–142 | 14–22 |
| Four-party only, today's limit | 2–3 | 58–64 | 143–153 | 2–3 | 58–64 | 143–153 |
| Four-party only, temporary link | 8–9 | 60–70 | 131–141 | 86–89 | 143–146 | 15–19 |
| Same, one most distant link kept | 7 | 61–68 | 135–143 | 72–76 | 138–144 | 33–40 |
| Same as temporary link, 25% refuse | 8 | 60–70 | 133–141 | 81–89 | 134–144 | 16–21 |

* **Setup capacity decides.** The new links must work before the old ones
  close. Within the limit of twice the target, four-party swaps almost never
  fit. Allowing each participant one temporary extra link lets 32–36 of the
  60 Devices take part at once.
* **X-BOT's shortcut costs the old neighbour a link.** A candidate with room
  accepts without d, so these rows include two-party changes (8–10 per
  round). o ends with one link fewer, in up to two cases below the target.
  Without the shortcut nobody lost a link or got a farther neighbour.
* **Connectivity held here.** No change split the graph. Mean path length
  stayed between 1.89 and 1.97 hops and the longest at 3. With about 11 links
  among 60 Devices this says little about large Sessions.
* Also requiring that c and o get no farther changed nothing in the
  four-party rows. With three distance bands and the most distant neighbour
  given up, it is already true.

Not tested: real messages and timeouts, concurrent swaps, failed link setup,
links carrying audio, changing contacts, measured locations. The replay
assumes that d knows its distance to o, which the protocol would have to
provide. A global check counted splits; a Device cannot make it. Refusals are
drawn independently per request. No links were changed.
