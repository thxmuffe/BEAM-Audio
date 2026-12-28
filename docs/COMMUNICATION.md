# Session communication inventory

The names below describe the existing wire protocol. See the [Swarm interface](SWARM.md) for the application boundary and the [earlier proposal](old-stuff/2026-12-27/COMMUNICATION.md) for background.

## Current signed records

The [topic definitions](../src/Swarm/session/gossip/swarm_gossip_record.erl) map binary
wire topics to typed atom kinds. What the gossip core needs itself
(paths, neighbours, presence, bans) is defined there. Every other topic has
an owner on one of the lanes: Device (the main one), chat, Session, streams, graph and playback ([DESIGN](DESIGN.md)
section 9, point 13). An owner names a topic with one of the kinds in
[swarm_gossip_owners](../src/Swarm/session/gossip/swarm_gossip_owners.erl), which set its
subject, delivery and retention, and receives what arrives through its lane's
own process ([swarm_gossip_lane](../src/Swarm/session/gossip/swarm_gossip_lane.erl)). Only fixed patterns select atoms. Dynamic
IDs remain binary. Both forms of collect_answer share one kind and have
separate validators. [Delivery](../src/Swarm/session/gossip/swarm_gossip_record.erl) is
one of `river` (through every node, kept and repaired), `neighbours` (one hop),
`path` (to one Device, directly or relayed), `setup` and `introduction`. The
wire frames keep their names (`river`, `neighbour`, `control`, `relay`).
Suffixes are omitted.
The table groups topics by behaviour. Retention here means in memory while
live, independent of saving across restarts.

| Topics | Delivery | Behaviour |
|---|---|---|
| publication, privileges | River | Author's latest declaration |
| volume_step | River | The Session's volume, 0 to 100: the own volume of the Device that made the first sound, then after each volume key pressed anywhere; the newest stands |
| calibrates | River | This Device has a speaker to calibrate |
| session_name, response_setting, ban | River | Decisions about a Session or Device |
| response, delays, kept | River | Measurements, summary, evidence about a specific revision |
| chat | River | One record per message ID for an hour; a longer line is up to 16 numbered parts (`chat:<id>:<n>`), shown once all have arrived |
| wish | River | Privilege requests propagate until handled. Setting requests propagate normally |
| privilege | River | Decision about a named Device |
| playback_step, playback_result | River | Targeted action and result, retained for 30 and 60 seconds respectively |
| collect_request | River | One collection with a deadline |
| watch_graph, watch_delay | River | Renewable requests for individual reports or merged measurements |
| collect_answer | Path | Individual answer or graph block via the request's return path |
| request, answer | Path | Retained read request and transient answer blocks |
| rating, playback | Neighbours | Latest state until path closure |
| here, neighbour | Neighbours | Transient departure or admission exchange |
| neighbour_search | Introduction | Bounded forwarding of the original signed search |
| path, neighbour_callback | Setup | Retained connection offer or transient callback |
| seek, feed, listen, stream, flow, observation | Path | Transient stream signalling |

Promises and observations describe intent. The code also carries actions,
questions and replies. The wire has no exhaustive promise/observation tag.
Topic definitions already enumerate subject, delivery, forwarding, retention,
lifetime and validation. Keep those independent. A Device subject alone
does not imply private delivery.

**Brute gossip** forwards full records with duplicate suppression.
**Optimized gossip** may substitute fingerprints on selected links per
author. Both aim to distribute the same live state. Only retained,
always-forwarded gossip without the current-runtime restriction qualifies.
The Device a record is about always gets it in full.
For example, playback_step and collect_request use brute gossip.
Chat has a separate staggered forwarding path. New links and periodic
repair use digest, offer and want for eligible state. Announce and prune
adjust transmission. These frames and the neighbour delay summary (fold)
are outside the signed topic list. Timing, expiry and loss can affect which
updates arrive. Equivalence under failures remains unverified.

## What newest means today

1. Retained records compete by (author, subject, topic). Ordinary local
   revisions use the greater of UTC milliseconds and the previous revision
   plus one. Response time can supply its own revision.
2. A higher revision replaces a lower one. Equal revisions are treated as
   duplicates. Different contents under the same key and revision could
   therefore leave two receivers with different first arrivals.
3. Across authors, `newest/2` and `values/1` both select the greatest live
   revision per subject and break ties with the greatest author ID. Reads
   respect signed deadlines as well as topic lifetimes.

First conformance cases to specify are opposite arrival orders, equal
revisions, expiry during repair, and a request whose return path breaks.
Compare observable results under the same delivery assumptions. A request
ID correlates replies. It provides neither anonymity nor authority.


## Proposed conformance cases

These are examples for discussion. They do not change the wire format.

| Input | Observable result to check |
| --- | --- |
| The same author publishes revisions 7 and 8 in either order. Both arrive while live. | Readers return 8. Replaying 7 cannot undo it. |
| Two authors publish the same revision for the same shared value. | Readers choose the greater author ID regardless of arrival order. |
| One author signs two contents for the same key and revision. | Today the first arrival wins locally. Decide whether readers must converge or report a conflict. |
| A fingerprint arrives before its record and the signed deadline passes during repair. | A late copy cannot make the expired value visible again. |
| A request for three distinct answers gets two and the return route breaks. | Proposed result at the deadline is two distinct answers and a deadline reason. A late reply cannot reopen the request. |

For eligible records, run the publication cases with brute and optimized
gossip. Compare visible values after delivery and before expiry. The last
case tests request completion independently of how the question travelled.
See [frames and timers](PROTOCOLS.md) for the current transport.
