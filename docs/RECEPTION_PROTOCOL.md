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

The previous document mixed this transport with an obsolete native relay
Session/chat API and ephemeral identities. It is [archived](old-stuff/2026-12-07/RECEPTION_PROTOCOL.md).
