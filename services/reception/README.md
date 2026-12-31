# BEAM Audio Reception

A **Reception** provides authentication, introduction and message routing for Devices.
It is a small Erlang service on Cowboy: `ba_reception_service` starts it and signs TURN
credentials, `ba_reception_cloudflare` fetches them from Cloudflare when that is turned
on, `ba_reception_socket` holds each Device's WebSocket, and
`ba_reception_sessions` routes messages. Core Reception configuration is `BA_RECEPTION_BIND` / `BA_RECEPTION_PORT` (or conventional `PORT`). Existing
hosted service addresses remain unchanged. Authentication and mailbox wire fields are stable transport contracts.
See [naming/migration](../../docs/DESIGN.md#78-names-and-stable-identifiers) and
[terminology and design](../../docs/DESIGN.md).

## Stable transport boundary

Keep Reception as small and stable as possible. It authenticates a Device's
Ed25519 connection, maintains live capability-addressed mailboxes, introduces
live endpoints and forwards bounded opaque envelopes. A mailbox's `session` field
is an opaque scope ID. Reception does not interpret Session privileges,
invitation credentials, clock policy, audio formats or the
signed contents of client messages. These remain in the clients' BEAM runtimes.

The `/reception` authentication domain `beamaudio-reception/v1:` and its wire field
names are fixed transport contracts, independent of product vocabulary. Ordinary
client feature, role or audio changes must work without deploying Reception.
Only an actual transport-contract or service-operational change needs a service
update; do not add aliases, a membership database or application logic here.

The separate [Device Web service](../../src/Apps/webapp/README.md) uses the same Cowboy
web server for an owner-local HTTP command API. It serves
frontend assets supplied by an app; Reception remains public authentication and
routing infrastructure. Neither service needs a Python bridge. There is no
change to the public service URL. The v3 reusable-invitation extension adds
capability-scoped live mailbox lookup; it does not elect Owners, claim names,
restore authority, store Sessions or prevent simultaneous starters. See
[membership semantics](../../docs/PROTOCOLS.md).

Each Device keeps an
outbound WebSocket connection for introductions and encrypted control messages.
Native hosts carry audio separately. Reception does not join Sessions or own
their histories. The full browser frontend lives in the sibling AVOIN
checkout; `/` here is only a small Reception landing page.

The earlier TURN deployment experiment is [archived](../../docs/old-stuff/2026-12-07/RECEPTION_README.md).
No service deployment is part of documentation cleanup.

## Run locally

From Git Bash on Windows, or on macOS/Linux with OTP 29 and rebar3 installed:

```sh
services/reception/run.sh
```

`build.sh` only compiles, into `builds/Swarm/Reception`. On Windows both use the core's
pinned OTP and rebar3 and fetch them when missing; nothing is installed system-wide.
`BA_OTP_ROOT` selects another OTP there. The default Reception is
`ws://127.0.0.1:8765/reception` and its landing page is `http://127.0.0.1:8765/`.
`BA_RECEPTION_PORT` changes the port.

New Sessions use the public BEAM Audio Reception configured in
`src/ba_device.app.src` (`default_reception_url`); an invitation
carries its Session's Reception, so joining needs no URL entry. Never use a
localhost URL on a different device: localhost always refers to that device.

The default belongs to BEAM Audio; app hosts can supply the OTP setting before
starting the shared runtime without editing that default. Invitations record
the effective URL, and native joins reject a link for a different Reception. The
current handler requires the `/reception` protocol/path; an arbitrary custom Reception
protocol handler is not a pluggable interface yet. iOS's `reception_resolver` callback
customizes DNS resolution only.

## Internet deployment

`render.yaml` defines a **single** Docker web service and its
`/health` check. The start page, `/health` and the log show the version. A
container has no Git history, so on Render it is the deployed commit, not 0.<commits>. The Dockerfile builds an Erlang release with rebar3.
The Render service `beamaudio` builds `thxmuffe/BEAM-Audio` on `main` with
root directory `services/reception`; this directory is the Docker
context and holds the Dockerfile. Automatic deploys are disabled: deploy with
`render deploys create <service-id> --wait`. Apps use
`wss://YOUR-SERVICE.onrender.com/reception` (`/reception` still works). Render terminates
TLS at its ingress; the container listens on `0.0.0.0:$PORT`. Other hosting can
use an equivalent HTTPS reverse proxy with WebSocket upgrades enabled.

The shared Reception runs in Frankfurt on Render's free plan:
https://beamaudio.onrender.com. Enter
`wss://beamaudio.onrender.com/reception` in each native app.
The service ID is `srv-dbu7fih42hec73bpsjv0`; automatic deploys are disabled.
Deploy a committed/pushed revision with the authorized Render CLI:

```sh
render deploys create srv-dbu7fih42hec73bpsjv0 --wait
```

Free instances can sleep after 15 minutes without inbound HTTP/WebSocket traffic;
the next connection wakes them, which can take about a minute. See
[Render's free-plan documentation](https://render.com/docs/free).
Test Windows and a rebuilt iPhone on separate internet connections.
An already installed older phone build cannot use the new transport. The Apple
targets have now been rebuilt on the Mac: the packaged Mac runtime passes public
WSS admission/chat/departure checks, and the signed physical iPhone authenticates
to the default Render Reception. A physical Mac–iPhone invitation and bidirectional
chat exchange also passes, with both nodes shown Running in the Mac graph.
Separate-access-network testing remains a further check.

Only `wss://` is accepted for public Reception addresses. Plain `ws://` is restricted
to localhost development. Clients verify certificate chains and hostnames.
The `reception_cacertfile` setting may select a private CA file without changing OS trust.
iOS preparation bundles public build-host trust anchors because BEAM cannot
invoke macOS certificate-store commands inside the phone sandbox.

## TURN relay

Devices that cannot connect directly use a TURN relay. Reception only gives them
short-lived credentials; without either setting below it offers no relay.

- **Your own coturn:** `BA_TURN_SECRET` and `BA_TURN_HOST` (`start.sh` lists the rest).
- **[Cloudflare's relay](https://developers.cloudflare.com/realtime/turn/):**
  `BA_TURN_CLOUDFLARE_KEY_ID` and `BA_TURN_CLOUDFLARE_KEY`, the ID and secret of a TURN
  key. With both set it replaces coturn; remove them and restart to go back. Keep the
  secret in the host's secret settings, never in `render.yaml`.

Cloudflare charges for traffic above its free part, so Reception limits new credentials
to 60 an hour per network address (one IPv4 address or IPv6 /64) and 1,000 an hour
in all. They last four hours and are renewed at half; a Device that reconnects gets the
same ones. Over the limit, or when Cloudflare does not answer, a Device keeps its
connection and is tried again after ten minutes. This bounds credentials, not traffic:
set a billing alert in Cloudflare too. On Render the address comes from its proxy's
`CF-Connecting-IP` header.

## Protocol and behavior

See [the Reception boundary](../../docs/PROTOCOLS.md#4-reception-boundary) for the wire contract,
credentials, bounds and restart behavior. There is no public node directory on
this endpoint. Erlang cookies, external Erlang terms and arbitrary RPC never
cross the relay. WSS protects each client-to-Reception connection. Application-envelope
protection belongs to the clients; the service handles opaque payloads.

Connections authenticate Device Ed25519 identities with fresh challenges.
A recipient owns per-session capability-addressed mailboxes. The Reception stamps the
sender identity and checks the destination mailbox scope. Clients' BEAM runtimes
validate invitations and incoming signed messages. No chat is stored server-side.

Mailbox lookup samples up to eight owners with live authenticated connections.
Up to four of them share the asker's network address (or IPv6 /64), in every
other place from the first, so nearby Devices meet in a large Session.
Disconnected entries can remain in internal bookkeeping until the five-minute
sweep expires them, but cannot occupy introduction slots. Process liveness is
checked even before the socket monitor's `DOWN` has been handled. This is an
introduction, not proof of Device-to-Device reachability or Session admission.

On socket loss clients reconnect with bounded exponential backoff, reopen their
mailboxes and watches. A Reception restart loses its routing
state; running nodes reauthenticate with the same in-memory keys and rebuild it.
There is no durable offline queue or exactly-once delivery. Sending while locally
disconnected fails; a disconnect after submission can still lose a message.
An initial admission timeout is a failed operation, not proof of peer death.

This first implementation uses one service instance. Multiple independent Reception
replicas would need shared routing; adding replicas blindly will split clients.
Audio, direct peer/NAT traversal, durable storage, accounts and the full browser
app are outside this milestone.

## Verification

```sh
# Unit and WebSocket tests.
cd services/reception
rebar3 eunit
# The packaged release boots.
rebar3 release
cd ../..
python3 tests/Reception/release-smoke.py
```

`tests/Reception/local_reception.py` is the local Reception fixture the Session
integration tests use (`start_reception`); it needs `build.sh` first. `BA_TEST_ERL`
selects another Erlang. The Docker image is not built by these tests: its first
Render deployment is its check.

## Dependency provenance

`rebar.lock` pins Cowboy, Cowlib and Ranch, the only dependencies; Gun 2.7.0 is
used by the tests. Cowlib 2.22.0 was the first release with the CVE-2026-43966 fix
([EEF advisory](https://cna.erlef.org/cves/CVE-2026-43966.html)). The Device runtime
and Device Web still pin the equivalent upstream Cowlib commit
`4401b858f2229abb3ea115c60924f6c77e5f8aa3`. rebar3 does not report security
advisories: check the three at https://osv.dev before deploying.
Keep dependency licenses with deployment and app bundles.
