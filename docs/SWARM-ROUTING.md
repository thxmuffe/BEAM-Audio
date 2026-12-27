# What a Swarm read costs

**Keep the single return hop for now.** The larger opportunity is to separate
short-lived reads from shared gossip storage. A relay needs to recognise the
request and know where to send an answer. Retaining the entire signed request
in both the gossip process and its shared ETS table deserves a closer look.

## Baseline on 27 December 2026

The [opt-in fixture](../test/ba_swarm_measure.erl) started 500 concurrent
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
inactive at timeout. This case had no partial blocks. [ba_reads](../src/session/requests/ba_reads.erl)
also holds received blocks while a reply is incomplete.

**B.** The [table](../src/session/gossip/ba_gossip_table.erl) filters expired
observations on read. Physical cleanup runs on the first store when a scan
is due, then sets the next scan 60 seconds ahead. A quiet relay can retain
expired entries indefinitely until another store or shutdown. With frequent
stores, a 60-second record can survive close to 120 seconds depending on scan
phase and clock alignment. The [return-hop lookup](../src/session/gossip/ba_gossip_send.erl)
reads the map directly without that expiry filter. Caller deadlines and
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
[1,200-byte limit](../src/network/ba_direct_path.erl) for a relayed full block.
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

## Next experiment

Audit who reads stored request records at origin, relay and responder. Compare
a compact, independently expiring entry against the baseline under identical
bursts. Keep the signature checks, first-arrival duplicate suppression, retry
IDs, old-peer behaviour and Device consent. Check quiet expiry, dropped final
blocks, simultaneous retries and B leaving. Measure retained bytes, cleanup
time and p99 completion alongside missing replies. Keep existing routing until
the comparison is convincing. For a third arm, test Iroh with an already
known C, including the case where only the original neighbour graph works.

## Reproduce

From BEAM-Audio with the rebar3 test profile compiled, run in a fresh VM.
The fixture takes about 66 seconds and is excluded from automatic EUnit runs.

```sh
d=$(mktemp -d)
erlc -Werror -o "$d" test/ba_swarm_measure.erl &&
  erl -noshell -pa "$d" builds/intermediates/control/test/lib/*/ebin \
    -eval 'ok=ba_swarm_measure:run(),halt().'
```
