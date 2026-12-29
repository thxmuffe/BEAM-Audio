# One Swarm request through a relay

A wants the name, playback offer and audio status of C. The only links are
A ↔ B and B ↔ C. B has no reason to interpret a speaker error. The first
[Swarm implementation](../src/Swarm/session/requests/swarm.erl) keeps the existing
request protocol and moves the asynchronous call out of the Device cache.

## What A knows

Previously [swarm_device_facts](../src/Swarm/device/swarm_device_facts.erl) spawned a
scoped worker, called `swarm_reads:read(Device, Read, 5000)` and sent itself
`{facts, Device, Result}`. Now it asks for one peer in the current swarm.

```erlang
Peer = swarm:peer(swarm:current(), Device),
Read = #{<<"read">> => <<"capabilities">>, <<"metrics">> => false},
{ok, Ref} = swarm:request(Peer, read, Read).
```

The cache stores the start time and Ref for Device. On
`{swarm, Ref, {reply, Peer, Caps}}` it checks the outstanding reference for
`swarm:peer_id(Peer)`, extracts facts and removes the pending entry. On
`{swarm, Ref, {done, Reason}}` it keeps the existing retry interval. A later
lookup can ask again ten seconds after the original lookup. Success is terminal
for this single-peer operation. No second done event follows.

The local Ref never travels on the wire. The handle captures the local Session
scope while the existing runtime still owns participation. The adapter runs
the same blocking read in a worker in that scope. This preserves the existing
worker count. It does not implement cancellation on cache exit. The reads
server monitors the worker, which can finish after the cache goes away.

## What C knows

The [read adapter](../src/Swarm/session/requests/swarm_reads.erl) binds the verified
requester and wire ID in a local callback. Swarm captures the receiving scope.
The [Device handler](../src/Audio/playback/reports/ba_inspection.erl) receives the
requester's identity for consent and an opaque handle for the answer.

```erlang
handle_read(Read, Peer, Request) ->
    swarm:reply(Request, answer_read(Read, Peer)).
```

The same `answer_read/2` validates and answers local reads. For remote reads
the result is `{ok, Value}` or `{error, Reason}`. The handler calls reply once.
The handle is a local Erlang value with no separate process or route table.
It can be passed to another worker and still sends in the original scope.
It does not enforce single use or expiry. An `ok` return means the adapter
submitted the blocks for sending. It gives no confirmation of delivery.

## What crosses the network

| Hop | Action |
|---|---|
| A → B | [swarm_reads](../src/Swarm/session/requests/swarm_reads.erl) creates a random request ID. [swarm_requests](../src/Swarm/session/requests/swarm_requests.erl) publishes a signed `request:<id>` addressed to C. Direct delivery to C fails. [swarm_gossip_send](../src/Swarm/session/gossip/swarm_gossip_send.erl) sends a sealed relay envelope to B. |
| B → C | [swarm_gossip_receive](../src/Swarm/session/gossip/swarm_gossip_receive.erl) verifies the record and stores the expiry and previous hop A in its private route table under `{A,C,RequestTopic}` before forwarding the signed request directly to C. A duplicate revision keeps the first hop. |
| C → B | C stores B as its previous hop. [ba_inspection](../src/Audio/playback/reports/ba_inspection.erl) allows the public read without metrics and obtains local capabilities. The worker encodes the result in up to 32 blocks of 720 bytes. Each signed `answer:<id>:<n>` names A as recipient. C looks up the request and relays via B. |
| B → A | B looks up the same key using the answer recipient, signer and request ID. Its saved hop is A, so it sends the block directly. A accepts blocks from C for the outstanding ID, assembles them by number and validates the decoded result before delivery. |

Only the small request can branch at an intermediate relay. At the origin,
setup in progress, no connected relays or an oversized relay send can lead
to Reception. With a saved return hop the answer follows it. Only a live,
verified mismatch between topic and payload IDs allows legacy addressed
delivery. Missing and expired routes stop the answer. See the [expiry
rules](SWARM-ROUTING.md#expiry-and-cleanup).

## Failure and lifetime

* **B leaves.** The stored hop can fail. The read has no immediate indication
  that B left. At 2.5 seconds A retries an incomplete read once under a fresh
  wire ID. A different path can win. The local Ref and original deadline stay
  fixed. Only idempotent reads use this retry.
* **Time runs out.** The five-second caller budget covers both attempts.
  An incomplete result yields `{swarm, Ref, {done, timeout}}`. The waiting
  entry and timers are cleared. Separately, C ignores requests more than
  ten seconds from its wall clock. The gossip record lifetime is 60 seconds.
  Ending a local wait does not erase relay state.
* **Two replies arrive.** Blocks are keyed by number. Completing a read
  removes its wire ID. A retry replaces the old ID and discards its blocks.
  Replies for retired IDs and wrong signers are ignored. The cache also
  drops a result if the Device was removed or its Ref changed.

## Evidence and limits

See [measured state, cleanup and routing alternatives](SWARM-ROUTING.md)
for the unanswered retry case.

[swarm_capabilities_via_one_relay_test](../tests/Swarm/unit/swarm_gossip_server_tests.erl) drives
three gossip states, the real reads server, signing, forwarding and the facts
cache. It substitutes transport endpoints and C's local capabilities. The
second case, `swarm_retry_after_relay_loss_test`, removes B before C sends.
The real retry timer fires and a new direct A–C path completes the original
lookup under a fresh wire ID. The [deadline tests](../tests/Swarm/unit/swarm_reads_deadline_tests.erl)
also check scope restoration, expiry and cleanup. Live link loss, scale and
physical playback remain untested here.

For [20 left-surround speakers](SWARM.md#freeze-a-calibration-group), freeze
the expected IDs once. Use a round reference and count each verified peer
once. If 19 reply ready, a duplicate from one of them cannot fill the missing
place. Report the missing ID and defer start. A replacement route may reach
that same speaker. A new speaker waits for the next round. This is a design
example only. [Group reads](SWARM.md#indirect-discovery-and-group-reads) now address
a frozen set of peers. Calibration commands still use direct neighbours.
