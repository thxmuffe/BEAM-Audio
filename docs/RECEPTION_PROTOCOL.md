# Reception protocol v1

The Reception relays messages over persistent outbound WebSockets. Native actors own
session memberships and chats; the service owns only authenticated socket routes,
scoped mailbox registrations and connection observations. This protocol carries
chat/control traffic, not audio, Distributed Erlang, ETF terms or arbitrary RPC.

## Address and session

Connect to `wss://HOST/reception`. Unencrypted `ws://` is accepted by the native
adapter only for localhost development. Public TLS chains and hostnames are
verified. A private test CA can be supplied explicitly; verification is never
disabled. One Reception instance is supported in this milestone.

Each client generates a fresh Ed25519 key pair in memory when its relay worker
starts. Its node ID is the 32-byte public key encoded as 64 uppercase hex
characters. Private keys are never sent or persisted. This is an ephemeral
runtime identity, not a user account or permanent hardware ID.

The server sends `{"op":"challenge","v":1,"nonce":"64_HEX_CHARACTERS"}`.
The client replies with `op=hello`, `v=1`, `id` and `signature`. The signature is
Ed25519 over the exact UTF-8 bytes `beamaudio-reception/v1:` followed by the nonce's
64-character uppercase hexadecimal representation. `signature` is 128 uppercase
hex characters. The server verifies possession of the private key, binds that
connection to the node ID, then sends `op=ready`, `v=1`, `id`.

A challenge is fresh for every socket and must be answered within ten seconds.
A new authenticated connection for the same public key replaces the old socket.
The server stamps the sender of every delivery; a payload's claimed sender does
not override that identity. Incoming IDs remain binaries and never become atoms.

## Mailboxes and routing

After ready, a node registers its own mailbox using
`{"op":"open","session":"32_HEX","mailbox":"32_HEX"}`. The mailbox is a
fresh 128-bit random capability, scoped to its owner and session ID. Mailboxes are
addressed by **both owner node ID and capability**, so another identity cannot
claim an existing recipient's address after a service restart. `op=close` with
`mailbox` removes the authenticated owner's registration.

To send, use `op=send`, `to` (recipient node ID), `mailbox`, `payload` and optional
`request`. `payload.session` must match the recipient mailbox's registered scope.
The recipient must currently be connected. A successful route delivers
`op=delivery`, `from` (authenticated sender), `mailbox`, `payload`. Unknown,
closed, wrong-scope and offline destinations return `op=error` with a bounded
reason; there is no offline message queue and no global directory.

Possessing a mailbox capability authorizes delivery to that mailbox, not session
admission or arbitrary member actions. The receiving node validates the payload
and admission token against its own current state. Members receive the mailbox
addresses needed to communicate with their admitted peers.

## Session discovery

### Capability-scoped lookup

After authentication, a client may send `op=lookup` with `request` (32 hex),
`session` (32 hex) and `mailbox` (32 hex). The service returns `op=found`, the same
`request`, and `owners`: up to 16 currently connected identity IDs advertising
that exact mailbox/Session pair. This is capability-scoped discovery, not a public
directory, Owner election, atomic claim or membership grant. Several identities
may advertise the same address. Disconnect/close removes an advertisement from
lookup; clients replay current registrations after reauthentication, which clears
old registrations for that identity. Unsupported/error/disconnected requests must
not be interpreted as a successful empty result.

Devices use it for Session discovery: every present
Device advertises one mailbox derived from the link's secret, and a lookup lists
all of them. The service needed no change for this.

Link and Session semantics are in [SESSION_MEMBERSHIP.md](SESSION_MEMBERSHIP.md). The
payload a Device sends is opaque to Reception: a sealed Session message
(`{"type":"session_gossip","session":ID,"packet":...}`); since the link
protocol was removed (2026-11-30) gossip is the only type.
Chat messages contain `id`, `sender`, `text`, `time` (Unix milliseconds). There
is no exchange of executable terms or dynamic module/function names.

The asynchronous admission path lets different nodes process each other's
requests without blocking their session workers. Leaving/removal closes the local
mailbox. Revoked invitation tokens rotate on remaining active issuers. These are
session semantics, not a claim of complete partition/concurrency reconciliation.

## Presence, failure and delivery semantics

`op=watch` with `nodes` requests connection observations. `op=presence` returns
`online` node IDs. Connected means the node has an authenticated socket to this
Reception; it does not prove that all its application workers are healthy. A missing
connection is not proof of VM death. Relay mode does not invent direct peer edges
in the graph; it shows session members and their observed relay connection status.

The server sends ping every 15 seconds; its inactivity timeout is 45 seconds.
Clients answer ping and reconnect after socket/process loss or failed initial
connection, with jittered exponential backoff from 500 ms up to 10 seconds.
Authentication has a ten-second deadline. On reconnection they reauthenticate,
reopen local mailboxes, restore watches and share current membership state.

Server restart loses routes and watches. Client keys, memberships, invitation
tokens and chat histories survive as long as their local actors survive. A client
restart creates a new session. Changing Receptions explicitly starts a fresh local
session rather than mixing memberships from unrelated routing authorities.

Delivery is live and best effort. Acceptance into a local socket queue is not a
remote application acknowledgment. There is no durable chat replay, catch-up or
exactly-once guarantee. Local sends/leave/removal while disconnected fail; a
disconnect after submission can still lose an event. Admission has a six-second
timeout. Existing partition/revocation arbitration remains prototype work.

## Bounds and trust

The initial limits are 4,096 retained sessions, 64 mailboxes per identity, 64 session
sessions per native actor, 64 members per relayed session, 256 watched identities,
16 pending admissions, 200 retained chat messages per session, 4,096 UTF-8 bytes per
chat and 128 KiB per WebSocket text frame. A connection accepts at most 512 frames
and 8 MiB per second. A slow recipient's application queue is limited to 256
messages before further delivery is rejected. Disconnected routing records expire
after five minutes; the native node can re-register them after reconnecting.

TLS protects each hop. The Reception can see payloads; this is not end-to-end
encryption. Invitations are bearer credentials and should be shared deliberately.
Resource bounds and authentication do not constitute a full public-service abuse
or availability guarantee. Do not expose Distributed Erlang or the legacy
unauthenticated node-name directory as the public relay.
