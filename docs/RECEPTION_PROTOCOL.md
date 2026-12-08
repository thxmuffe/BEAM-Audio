# Current Reception boundary

Connect to `/reception` over an authenticated WebSocket. The service challenges
the Device's Ed25519 connection identity; the signature uses the established
`beamaudio-reception/v1:` authentication domain. Reconnecting does not require
a new permanent Device identity. Keep wire names stable across product changes.

Authenticated Devices open capability-addressed mailboxes with an opaque
`session` scope. They can look up matching advertisements, watch connection
observations and send bounded opaque envelopes. The server stamps the sender;
client code validates Session admission and signed contents. There is no
server-owned Session membership, privilege policy, chat history or audio engine.

Lookup is an introduction, not proof of liveness: the current service can sample
disconnected advertisements until its sweep removes them. New authenticated
connections clear their prior mailbox/watch registrations; clients reopen them.
Delivery is live/best-effort, with no durable application queue or exactly-once
acknowledgement. Media never travels through this WebSocket protocol.

The current source of exact operations/bounds is
[ba_reception_sessions](../services/reception/erlang/ba_reception_sessions.erl)
and the [service guide](../services/reception/README.md). Client integration is
in src/network/reception. Ordinary client features must not require changing
the public service or making it interpret application messages.

## Connection cost and the TURN relay

Render's proxy drops a WebSocket idle for about 100 s, so Reception pings
each connection once every 60–90 s, at a random time per connection so pings
to many Devices never go out together. Its own idle timeout is 180 s. TCP
keepalive lets the OS close connections to Devices that vanished; a send to
one fails within its send timeout. Once Reception is used only for joining
(below), settled Devices hold no connection and need no ping.

Connected Devices receive time-limited TURN credentials (`op: turn`), renewed
at half their lifetime. The relay runs on its own VM because Render takes no
public UDP; Render sets `BA_TURN_SECRET`, `BA_TURN_HOST` and `BA_TURN_LOCAL=0`.
The secret must have no trailing newline, or every allocation fails with 401.

## Proposal: Reception only for joining (not implemented)

Principle: Reception is used only for joining. It keeps no connection to
settled Devices, so its load follows the rate of joins, not the number of
Devices. Many Reception instances can then serve thousands of
simultaneous joins.

- **Who is reachable:** a joining Device stays connected until it has its
  first neighbours. A member below its neighbour target counts as joining too
  (it searches the same way), so it is briefly connected as well.
- **Introduction:** per Session (invitation scope) Reception lists the
  Devices connected right now, at most 200, newest first. A joining Device
  gets up to 8 of them at random; introduction and ICE setup go through those
  live connections, as today. A Device leaves the list when it disconnects,
  so no missing-reports or checks are needed.
- **Never an empty Session:** if every member is settled, nobody is connected
  and a joiner could not be introduced. Settled members therefore check in
  briefly (about 30 s) at random times. Each Device scales its interval with
  the Session size it sees in gossip, so on average 2–4 members are connected
  per Session whatever its size. A joiner waits connected until one arrives.
- **After joining:** setup for further paths travels over neighbour links.
  TURN covers paths that cannot connect directly, replacing gossip relayed via
  Reception. A check-in also renews TURN credentials (24 h lifetime).
- **Scaling Reception:** a Session's introductions must meet on one instance.
  Sessions can be spread over instances by their scope (for example the
  invitation names the instance, or a hash of the scope picks it), so
  instances share no state.

A stored address list without live connections was considered and rejected:
Devices behind NAT drop unsolicited packets, saved public ports go stale
within minutes, and both sides must exchange candidates at the same time.
Reception also cannot verify a missing-report for a Device it cannot reach.

Open questions: the check-in length and target count of connected members,
how instances are chosen per Session, and how long a joiner waits before it
reports that no member could be reached.

The previous document mixed this transport with an obsolete native relay
Session/chat API and ephemeral identities. It is [archived](old-stuff/2026-12-07/RECEPTION_PROTOCOL.md).
