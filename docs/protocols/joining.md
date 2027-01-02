# Joining a Session

How a Device with an invitation link becomes a member and finds its
neighbours. Message layers and keys are in [PROTOCOLS.md](../PROTOCOLS.md).
Code: [swarm_join](../../src/Swarm/session/swarm_join.erl),
[swarm_membership](../../src/Swarm/session/swarm_membership.erl),
[swarm_neighbours](../../src/Swarm/session/swarm_neighbours.erl),
[swarm_direct_path](../../src/Swarm/network/swarm_direct_path.erl).

## What a Device needs

Only the link. There is no member list and nobody admits anyone: the link
gives the Session ID, the keys and the Reception mailbox. The Device signs its
own join certificate, and every record it writes carries it.

## Steps

1. **Start** (`swarm_join`). The Device checks the link, derives the keys
   and becomes `authorized` in that Session. Nothing is sent yet.
2. **Ask Reception for contacts.** Each lookup names up to 8
   Devices that are in the mailbox now. Reception sees the mailbox, never
   the secret or a record. If the Device tries contacts and exhausts the
   list below target, it asks once more during the same search. Untried
   contacts go first. If the refresh fails or returns no new candidates,
   known contacts can be tried again. The search deadline stays fixed.
3. **Probe** (`swarm_direct_path`). For each contact, the two Devices exchange
   ICE setup (`path` records) through Reception and try a direct path. The
   Device with the smaller ID controls ICE. On a first join at the default
   target of 7, three contacts are probed together.
4. **Introduce.** Once a path is up, this Device sends `introduce` with its
   search ID. The contact passes it on to its own neighbours (at most 3 hops,
   2 neighbours each). A Device that hears it and has room calls back: it
   sets up a path through Reception.
5. **Ask to be neighbours.** The Device sends `neighbour` (`request`) to the
   Devices that are ready, as many as it has room for. Each answers
   `accepted` or `full`. It is resent every second while the search runs.
6. **Accepted.** Both sides count the edge. The path now carries the river
   (Session-wide records) and the neighbour's records. Gossip repair fills
   in what the Device missed.
7. **Search ends** after 20 s or at the target. Probes that led nowhere are
   closed. A Device below target searches again after 5 s, doubling up to
   60 s; a Device with no neighbours searches again at once.

| Who | Sends | To | How |
| --- | --- | --- | --- |
| New Device | lookup | Reception | WebSocket |
| Both | `path` (ICE setup) | each other | through Reception, later direct |
| New Device | `introduce` | a connected contact | direct, then 2 more hops |
| Any Device | callback `path` | the introduced Device | through Reception |
| New Device | `neighbour` request | ready Devices | direct |
| Asked Device | `neighbour` accepted / full | the asker | direct |

## Rules

- A Device accepts at most twice its target, so a small Session can still
  grow after everyone's first search.
- A neighbour that leaves sends `here=false` to its neighbours and closes the
  path. A path that fails is closed too; repair searches again.
- Banned and excluded Devices are never probed or accepted.
- Joining announces nothing Session-wide: presence is only between neighbours.

## Signed neighbour records

[neighbour.cddl](neighbour.cddl) describes the current sender's untagged COSE_Sign1
for neighbour requests, replies and orderly departure. It excludes the outer
sealed frame, discovery and ICE setup. The outer `join` is the 64-byte join
certificate. The nested `value.join` is a 32-character uppercase hexadecimal
search ID echoed in the reply. The subject must differ from the author.
Departure has no subject field and carries `here=false`.

Verify the signature over the original payload with external AAD formed by
concatenating `beamaudio-gossip-record/v4:` and the Session ID in its existing
hexadecimal text form. Check the join certificate, link context and revision
separately. Revisions are positive UTC milliseconds with at most five minutes
of future skew. Neighbour records expire after eight seconds and departure
after ten. Schema validation alone does not establish validity.
