# What a Swarm read costs

**Relays and responders now keep one compact return hop per incoming peer read.**
The [gossip owner](../src/Swarm/session/gossip/swarm_gossip_server.erl) manages a private
table in each swarm. The [paired experiment](#compact-storage-experiment)
measured 65% less relay ETS growth. The origin, collections and watches keep
their existing storage. The baseline below describes the earlier relay path.

## Baseline on 27 December 2026

The [opt-in fixture](../tests/Swarm/unit/swarm_measure.erl) started 500 concurrent
public capabilities reads from A to C without replies. This deliberately
bypasses the Device facts cache's coalescing. Each real Swarm worker used
the five-second deadline. The fixture intercepted the outgoing gossip casts,
signed and sealed them, opened and verified them, then stored them as one
B would in the [A–B–C trace](SWARM-READ.md). Each retry got a new wire ID.

| Sample after start | Waiting at A | Live timers | Monitors | B records in map / ETS | B ETS growth |
|---|---:|---:|---:|---:|---:|
| 91 ms | 500 | 1,000 | 500 | 500 / 500 | 530,488 B |
| 2,622 ms | 500 | 500 | 500 | 1,000 / 1,000 | 1,042,488 B |
| 5,008 ms | 0 | 0 | 0 | 1,000 / 1,000 | 1,042,488 B |
| 66,032 ms, idle | 0 | 0 | 0 | 1,000 / 1,000 | 1,042,488 B |
| 66,044 ms, after one new store | 0 | 0 | 0 | 1 / 1 | 19,512 B |

Samples follow completion of each batch. The timers are set for 2,500 and
5,000 ms per read. Sampling times include fixture work and scheduling.

**A.** The waiting map measured 227,432 bytes initially and 207,576 after
retry. The 500 monitored worker processes reported 1,439,008 bytes combined,
about 2.9 kB each. All original workers exited and every sampled timer was
inactive at timeout. This case had no partial blocks. [swarm_reads](../src/Swarm/session/requests/swarm_reads.erl)
also holds received blocks while a reply is incomplete.

**B.** The [table](../src/Swarm/session/gossip/swarm_gossip_table.erl) filters expired
observations on read. Physical cleanup runs on the first store when a scan
is due, then sets the next scan 60 seconds ahead. A quiet relay can retain
expired entries indefinitely until another store or shutdown. With frequent
stores, a 60-second record can survive close to 120 seconds depending on scan
phase and clock alignment. The original return-hop lookup
read the map directly without that expiry filter. Caller deadlines and
incoming record checks remain separate. The first new store took 11.4 ms
including signing, sealing, opening, verification and removing 1,000 records.
This single observation cannot isolate sweep latency.

## How much is the return hop?

For the same 1,000 verified rows, removing only `reply_via` in a comparison
table saved 80,000 bytes, **7.7% of the measured ETS growth**. A sampled
`{Key, Record}` occupied 808 heap bytes with the hop and 728 without. This is
one previous peer per accepted request at B. No peer stores the entire path.

A separate synthetic ETS comparison with 1,000 rows shaped as
`{{Author, Subject, Topic}, PreviousPeer, Revision}` grew by 370,488 bytes,
about 64% less than the full table. Same table options, two fixed 64-byte
hex Device IDs and 1,000 distinct request topics. This only sizes a candidate
representation. It omits expiry indexing and assumes no other consumer needs
the packet, value or other metadata. Audit those dependencies first.

The signed request was 377 bytes, 441 sealed directly and 498 sealed for
relay. A separate signed 720-byte answer block at index 31 measured 1,039,
1,103 and 1,160 bytes respectively. That leaves **40 bytes** inside the
[1,200-byte limit](../src/Swarm/network/swarm_direct_path.erl) for a relayed full block.
These sizes exclude lower transport headers.

Heap estimates use `erts_debug:size/1` times word size. ETS figures use the
change in `ets:info/2` memory from an empty table. The signed request referenced
a 458-byte backing binary. Shared and off-heap binaries, allocated capacity,
timer storage and process heaps have different accounting. Do not sum these
numbers as total RAM. This measures a local burst on 64-bit OTP 29, without
live links, real network fanout, audio, mobile scheduling or alternative
libraries. It gives no throughput or global capacity estimate.

## Alternatives for A → B → C

| Option | Where the return state goes | Fit for Swarm |
|---|---|---|
| Existing reverse hop, compacted | B retains the request key, freshness and A as previous peer. C retains B. | Smallest change. Keeps arbitrary neighbours and existing wire. B disappearing still requires recovery. |
| [Iroh bidirectional stream](https://docs.rs/iroh/latest/iroh/endpoint/struct.Connection.html#method.open_bi) | A opens a stream on an A–C QUIC connection. C writes back on that stream. Iroh manages connection and [relay infrastructure](https://docs.iroh.computer/add-a-relay). | Best first library comparison for a known endpoint. A–B and B–C alone do not establish A–C. If B proxies two streams, B still binds them together. Measure cold setup separately from a reused connection. |
| [libp2p request-response](https://docs.rs/crate/libp2p-request-response/latest) | One substream per request. A [circuit relay](https://libp2p.io/connectivity) can carry a connection via a cooperating relay with reservations and resource limits. | Similar known-peer model. Useful if adopting libp2p negotiation too. An arbitrary gossip neighbour does not automatically provide a circuit. |
| [Zenoh queries](https://spec.zenoh.io/spec/1.0.0/data-plane/query.html) | The [routing implementation](https://github.com/eclipse-zenoh/zenoh/blob/main/zenoh/src/net/routing/dispatcher/queries.rs) tracks pending queries by outgoing connection and request ID. | Closest match for routed discovery and multiple responders. Moves correlation into middleware. Test timeout, target selection and distinct responders before using it for groups. |
| [NATS request/reply](https://docs.nats.io/concepts/request-reply) | A supplies a reply inbox. C publishes to it. NATS routes by subscriptions. | Useful between Reception workers. Ordinary reads would then require access to NATS. A default single response also needs adaptation for blocks or multiple peers. |
| [CoAP stateless intermediary pattern, RFC 8974 §4](https://www.rfc-editor.org/rfc/rfc8974.html#section-4) | B encodes return information in a token echoed by C. Each intermediary can add overhead. | Closest option to removing per-request return state at B. Two raw 32-byte IDs already exceed 40 bytes. Requires a new envelope, bounded tokens and replay handling. Duplicate suppression and recovery after a broken path remain separate. |

None of these comparisons assumes a latency advantage. Switching the reply
path alone leaves full records behind if requests still use current gossip.
GossipSub, Plumtree and HyParView address dissemination or neighbour selection,
so they do not supply a private response channel on their own.

## Compact storage experiment

The [route store](../src/Swarm/session/gossip/swarm_read_routes.erl) is a private ETS set owned by
one swarm's gossip process. The fixture acts as that
owner. The usual row is `{{Author, Subject, RequestTopic}, ExpiresAt, PreviousPeer}`.
Only mismatched legacy IDs require an extra lookup entry.
The full packet is available during validation and forwarding. Afterwards the
store discards the packet and decoded payload. One entry handles every
answer block. Deleting it after the first block would break larger replies.

### Consumer audit

| Location | What needs to survive |
|---|---|
| A, origin | [make and sign_own](../src/Swarm/session/gossip/swarm_gossip_server.erl) consult prior values and revisions. The [reads server](../src/Swarm/session/requests/swarm_reads.erl) separately owns timers, callers and incomplete answers. Origin behaviour stays unchanged, including looped-back requests from A. |
| B, relay | [keep and applied](../src/Swarm/session/gossip/swarm_gossip_receive.erl) compare revisions before forwarding. Equal or older revisions cannot replace the first hop. A newer revision can. [send_answer](../src/Swarm/session/gossip/swarm_gossip_send.erl) needs both endpoints and the request topic to recover that hop. |
| C, responder | The Device handler consumes the validated payload. The reply handle binds the requester and request ID. C needs the same return lookup as B, including the case where the incoming hop is unavailable. |
| Diagnostics | [trace_received](../src/Swarm/session/gossip/swarm_gossip_heard.erl) runs once when the private store accepts a new revision. Duplicates remain suppressed after the trace ring wraps. |
| Other gossip | Reads are addressed, finite and excluded from river repair and durable storage. Lane replay selects infinite lifetimes. Current explicit replay callers request chat and publications. Collection questions and watches also have return hops, but use other delivery and renewal rules. They remain in the general store. |

### Initial paired results (before idle table release)

Both stores received the same verified rows in one run on 64-bit OTP 29.
The fixture looked up each new route and checked that it returned A. The
private table has no second process map. The figures below compare ETS growth
above each table's own empty size, excluding the existing process map.

| Stage | General gossip ETS | Private routes ETS | Rows, general / private |
|---|---:|---:|---:|
| 500 first attempts | 530,488 B | 190,488 B | 500 / 500 |
| 500 retries, then caller timeout | 1,042,488 B | 362,488 B | 1,000 / 1,000 |
| Idle at 65.03 s | 1,042,488 B | 18,488 B | 1,000 / 0 |
| First subsequent write | 19,512 B | 18,832 B | 1 / 1 |

The private table itself initially cost 2,496 bytes. Including that fixed
cost, the peak saving against growth of an already running gossip table was
677,504 bytes. After cleanup the private table still occupied 20,984 bytes.
For a very small swarm the additional table can cost more than it saves.
The [cleanup experiment](#expiry-and-cleanup) below now releases this allocation.

The fixture scheduled one sweep 60 seconds after the first arrival and
another five seconds later while entries remained. The first removed one row
in 910 µs and the second removed 999 in 1,166 µs. General storage still held
all 1,000 until the next write. That write took 11,476 µs including packet
processing and both storage paths. These timings measure different operations.
Repeated full scans under sustained load remain unmeasured.

The [isolated lookup comparison](../tests/Swarm/unit/swarm_measure.erl) used 1,000
keys and fresh copies for queries. Two batches of 100,000 hits each took
9.79–9.90 ms for the existing map lookup and 14.83–15.01 ms for private ETS
including a clock read and lifetime check. The difference was about 51 ns
per hit. This measures a local lookup only. Neither networking nor end-to-end
p99 latency was measured.

### Paired forwarding check

The [gossip fixture](../tests/Swarm/unit/swarm_gossip_server_tests.erl) ran each case with general
storage and again with private routes. The reader A kept its ordinary store.
B and C each had a distinct private table in compact runs. The test checked
that the request key was absent from their general record maps and that the
private entries pointed to A and B respectively.

| Scenario | Observed with both stores |
|---|---|
| A → B → C → B → A | Signed capabilities arrived at A and updated the Device facts cache. |
| Duplicate from another neighbour | One forward and one trace, even after 512 intervening traces evicted the initial trace. The answer used the first incoming neighbour. |
| B disappears before C sends | A retried immediately over the new A–C path. The fixture dropped this attempt and the timed fallback succeeded. |
| Final block delayed past retry | A held block zero. The delayed signed final block from the old attempt left the new attempt empty. Both new blocks returned through B and completed the original lookup. |
| Older sender with unrelated topic and payload IDs | C found no matching return entry and used the newly available direct path to A. |

After integration the fixture exercises the same code as the normal build.
The [receiver](../src/Swarm/session/gossip/swarm_gossip_receive.erl)
uses the acceptance result to trace a new revision once. The existing map is
immutable, whereas an ETS insert is already visible to a subsequent lookup.
The [sender](../src/Swarm/session/gossip/swarm_gossip_send.erl) looks up the
return hop for every answer block. Signing, verification, forwarding, reassembly and retry use the real
code. The fixture supplies transport endpoints and C's capability values.
No live traffic, sustained load or p99 comparison was exercised.

### Expiry and cleanup

The compact store uses the signed request revision plus the topic
lifetime (currently 60 seconds). The existing five-second capabilities wait
and the lifetime of an answer block are separate. A fresh answer cannot
extend the request. The [route lookup](../src/Swarm/session/gossip/swarm_read_routes.erl) checks
the deadline before every block, even while the cleanup timer waits.

| Evidence at the sender or relay | Compact behaviour |
|---|---|
| Matching endpoints and live request ID | Use the first incoming hop. |
| Verified older request with different topic and payload IDs | Keep duplicate detection under the original topic. An alias scoped to both endpoints and the payload ID permits the existing addressed fallback until the same expiry. |
| Expired, swept or unknown request | Stop with `{error,no_read_route}`. No direct attempt, fanout or Reception fallback. |

This deliberately narrows compatibility. An intermediate peer that never
saw the request cannot infer a legacy request from an answer alone. It will
drop that answer, including after a restart. A live legacy responder can
still send directly to the requester, as tested. No expired-ID history is
needed. Collection routing is unchanged.

The first accepted read creates a private table and arms one timer for its
expiry. A sweep deletes expired entries, checks again in five seconds if
rows remain, and deletes the whole table when empty. Another burst starts
with a new table and timer reference. A stale timeout cannot sweep a later
burst. A later arrival with an earlier deadline can remain allocated until
the scheduled sweep. Lookup already rejects it at its own deadline.

In the 500-read rerun the compact table used 364,984 bytes total for 1,000
attempts. Sweeps at 60.024 and 65.026 seconds took 611 and 1,823 µs. The
second released the entire table while general storage still contained all
1,000 records. The next write created a 2,840-byte table. These are local
fixture observations, not timing guarantees.

The [timer tests](../tests/Swarm/unit/swarm_read_routes_tests.erl) exercise two bursts,
stale references, a surviving retry, and legacy ID expiry. The [forwarding
fixture](../tests/Swarm/unit/swarm_gossip_server_tests.erl) checks that neither a responder nor a
relay sends a fresh answer to an expired request before or after a sweep.
The `relay_owner_releases_idle_routes_test` case sends a signed read near
expiry through the GenServer and checks that its own timer releases the
private table without further traffic.

## Mixed-version phone test, 27 December 2026

Three silent Mac CLI Inspectors and two physical AVOIN phones used a fresh
Session. The Mac builds shared compiled dependencies and unchanged modules,
with gossip modules from `bb37794` (general) and `11527a0` (compact).
Both Mac builds directly requested capabilities with metrics from each phone.
A third compact Inspector then used one Mac relay at a time, temporarily
excluding and forgetting other direct paths. Only the Mac relay changed
between the two relayed runs. The phones kept their installed builds.

| Phone and path | Reads per build | General median / max ms | Compact median / max ms |
|---|---:|---:|---:|
| XR 0.1116 direct | 20 | 25.2 / 43.8 | 25.8 / 2528.8 |
| 12 mini 0.1108 direct | 20 | 92.4 / 275.6 | 106.5 / 244.5 |
| XR through Mac | 10 | 37.2 / 76.7 | 37.8 / 71.8 |
| 12 mini through Mac | 10 | 74.9 / 208.7 | 78.4 / 209.6 |

All 120 returned capabilities. Times use requester monotonic network handoff
timestamps within each serial CLI call, from the first 441-byte direct or
498-byte relay send to receipt of the final matching block. Matching used
peer, time window and packet sizes, without wire IDs. XR replied in one
block and the mini in two. One direct XR request retried after 2.5 seconds.
The nearest-rank p99 equals the maximum for these small samples. Direct
runs alternate callers and do not exercise a changed relay. Relayed runs
were sequential, general first. No speedup or reliable tail difference
is established. These were Inspect reads with a seven-second limit.

### Relay loss

* Closing the compact link during a mini read and allowing the older relay
  produced a retry after 2.502 s. Both links were available at retry and
  the first complete answer came through the older relay after 2.722 s.
* A read completed through the older relay before its stop took effect.
  A subsequent read still sent to the stopped relay and the compact relay.
  Closing the compact link and allowing a direct mini path led to a direct
  retry at 2.501 s. The call timed out. Three subsequent direct reads
  succeeded. The evidence cannot distinguish a lost request, incomplete
  answer or a link becoming usable too late. This was a compound failure,
  not a controlled comparison of recovery times.

Use a temporary BA_CLI_HOME **and** an empty BA_DEFAULT_SETTINGS for this
test. Initially the master config restored an existing Session after a
creation error. Its link was opened on the phones before the error was
caught. Both initial Inspectors were killed. Only the verified fresh
Session contributed measurements. All temporary CLI Devices were stopped.

## Retry after relay loss

During the phone test [swarm_reads](../src/Swarm/session/requests/swarm_reads.erl) scheduled one retry at
2,500 ms from admission if the remaining budget exceeds that delay.
It gives the retry a fresh wire ID, discards partial blocks and keeps the
original deadline. A path_connected event triggered gossip repair alone. A locally accepted direct send skips relays
and does not confirm delivery. In the phone test the direct retry used
the last attempt, leaving about 4.5 seconds with no further send.

A temporary variant of the three-peer gossip fixture removed B before C
could return the first answer to A, then connected A and C at about 300 ms.
It used real read and gossip handlers with simulated datagrams and a
five-second capabilities read. For the early case the fixture injected
the existing retry message after path_connected. One observation per case,
in milliseconds from the start of the read.

| Retry trigger | C sent answer | A finished |
| --- | ---: | ---: |
| Timer | 2504 | 2522 |
| Direct path | 303 | 304 |
| Timer, reply dropped | 2503 | 5001 timeout |
| Direct path, reply dropped | 303 | 5001 timeout |

This reproduces one sufficient cause of timeout. The phone trace lacks
responder evidence to establish whether the direct request arrived.

### Implemented retry policy

A read started without a direct path can now retry once extra when its
target becomes a connected neighbour, even after the timed retry.
The read server checks local connectivity again and skips partial answers.
Each attempt uses a new wire ID. The 2,500 ms fallback (when scheduled)
and caller deadline stay at their original absolute times, so two attempts
can be close together. The trigger uses connectivity at admission, not
confirmation of the actual first hop. Local fixtures
and the phone test below have exercised it.

### Phone test of the retry, 27 December 2026

A Mac Device read capabilities from a phone through a single Mac relay. The
relay was frozen just before the read, then a direct path was allowed. The
control was the same build without the immediate retry. Runs alternated, nine
per phone and build, in a silent Session.

| Phone | Build | Answered | Median wait after the direct path |
| --- | --- | ---: | ---: |
| iPhone XR | immediate retry | 6 of 9 | 31.5 ms |
| iPhone XR | control | 5 of 9 | 654.5 ms |
| iPhone 12 mini | immediate retry | 4 of 9 | 13.5 ms |
| iPhone 12 mini | control | 2 of 9 | 316 ms |

With the immediate retry, a path that arrived after 2.5 seconds still
produced an answer. All eight of its timeouts had no direct path within seven
seconds. The control timed out twice although a path had formed, because its
only retry was already spent. The earlier phone timeout is consistent with
that, but not proven. What limits recovery now is the time a new direct path
takes to form. The samples are too small to compare success rates.

### Why a new direct path takes seconds, 27 December 2026

Three local CLI Devices in a line, A–B–C, lost B. Up to 14 such Sessions ran at
once, so times include some load.

- **Noticing.** When B freezes, A and C notice after about 8 seconds: ICE gives up
  on a pair after 8 seconds of silence, checked every 4. The new path then took up
  to 2 seconds. Four runs took 8.6 to 10.1 seconds in all.
- **Two setups that wait for each other.** An old, half-finished path can remain
  on the controlling side (the smaller Device ID). When the other side starts
  afresh, its setup answers nothing (`to` null), and `swarm_direct_path:answer/3`
  ignored it because the controller has no remote credentials yet. Neither side
  sent again until the 12-second setup deadline. This also happened when B leaves
  properly: 5.2 to 5.9 seconds in the 6 runs with the leftover on that side, 2.0
  to 3.1 in the other 10.
- **The phone test's method.** It excluded the phone and lifted that as the relay
  failed. A search already running had left the phone off its contact list, and
  lasts 20 seconds. Three local runs took about 7 seconds this way. This may
  explain some of the phone timeouts, but the phones were not retested.

The controller now sends its current offer again in the second case. All 8 runs
where B left then took 2.6 to 3.0 seconds, 2 of them with the smaller ID on the
side that used to wait. The side with the smaller ID needs the new version. The
phones were not retested. How fast a silent relay is noticed is unchanged.

## Known routes, 29 December 2026

In a Session of about 150 Devices, relay copies were about 90% of one Device's
gossip bytes: every read of a distant Device reached everyone.

A Device remembers the neighbour that delivered a shared record, read answer
or collection reply from each Device (`swarm_gossip_heard:learn_way/2`).
Both collector and relays learn from graph replies, so the first detail read
can follow the graph back to the respondent. A read goes there
in a `route` message. Only the requester starts a flood when it lacks a usable
next hop. Explicitly flooded reads still branch at relays.

An unanswered read was tried again by forgetting the way, which flooded it. A busy
target looks like a broken route, so overload made floods, and floods made overload.
Since 30 December the second try turns to another neighbour and lets that one route
it. A relay with no usable hop now tries one connected
neighbour other than the sender or target, preferring healthy candidates. It
keeps the question routed and does not save the guess. Duplicate suppression
stops loops. This bounds fan-out per hop, with no fixed hop limit. A detour
can miss a reachable target. Protocol discovery still stops at a dead end.

In `gossip_kinds.relay`, `dead_end` counts stranded routed reads, including
those with no candidate. Detours count as `routed`. Floods start at `no_route`
and continue as `passed_on`. Older relays can still flood at a dead end.

Local run, 24 silent Devices in one VM, the same Device reading all of them:

| | Relay copies made in the VM |
| --- | --- |
| Before | about 1,300 flooded |
| First round, routes not yet learned | 800 to 1,000 flooded |
| Second round | 0 flooded, 5 to 11 routed |

## Reproduce the local storage fixture

From BEAM-Audio with the rebar3 test profile compiled, run in a fresh VM.
The fixture takes about 66 seconds and is excluded from automatic EUnit runs.

```sh
d=$(mktemp -d)
erlc -Werror -o "$d" tests/Swarm/unit/swarm_measure.erl tests/Swarm/unit/swarm_read_routes_tests.erl &&
  erl -noshell -pa "$d" builds/intermediates/control/test/lib/*/ebin \
    -eval 'ok=eunit:test(swarm_read_routes_tests),ok=swarm_measure:lookup_cost(),ok=swarm_measure:run(),halt().'
```
