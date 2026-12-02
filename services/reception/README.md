# BEAM Audio Reception

A **Reception** provides authentication, introduction and message routing for Devices.
The current Phoenix/WebSocket service uses `ba_reception_sessions`; core Reception
configuration is `BA_RECEPTION_BIND` / `BA_RECEPTION_PORT` (or conventional `PORT`). Existing
hosted service addresses remain unchanged. The explicit namespace migration
changed the authentication domain and mailbox scope field; deploy matching
Reception/client versions once for that migration.
See [naming/migration](../../docs/NAMING.md) and
[canonical terminology](../../docs/TERMINOLOGY.md).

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

The separate [Device Web service](../../apps/device_web/README.md) uses the same Cowboy,
Ranch and patched Cowlib versions for an owner-local HTTP command API. It serves
frontend assets supplied by an app; the Reception remains public authentication and
routing infrastructure. Neither service needs a Python bridge. There is no
change to the public service URL. The v3 reusable-invitation extension adds
capability-scoped live mailbox lookup; it does not elect Owners, claim names,
restore authority, store Sessions or prevent simultaneous starters. See
[membership semantics](../../docs/SESSION_MEMBERSHIP.md).

The Phoenix/Cowboy host supervises Erlang relay workers. Each Device keeps an
outbound WebSocket connection for introductions and encrypted control messages.
Native hosts carry audio separately. Reception does not join Sessions or own
their histories. The full browser frontend lives in the sibling OpenSound
checkout; `/` here is only a small Reception landing page.

The 2026-11-20 rename deliberately changes the mailbox scope field to `session`.
Clients and Reception must both run that protocol; an older deployed Reception
cannot route new clients. The authentication domain remains unchanged.

## TURN relay in the same container (2026-12-02)

This section describes the optional relay experiment. The [direct transport
plan](../../docs/PLAN.md#direct-transport) supersedes its proposed deployment.

Some networks allow no direct path between Devices: Wi-Fi that isolates its
clients and has no NAT hairpinning (school and office login networks),
or carrier NAT on both sides. The container image therefore also runs
[coturn](https://github.com/coturn/coturn) as a separate process
(`start.sh`). When a Device selects a TURN path, coturn forwards every
datagram on that path, including gossip or native audio. With `BA_TURN_SECRET` set,
Reception sends each authenticated Device a `turn` message after `ready`:
coturn's time-limited REST credentials (username `EXPIRY:DEVICE_ID`, password
the HMAC-SHA1 of it under the secret), renewed at half their lifetime. The
secret never leaves the container. Older clients ignore the message.

| Variable | Meaning |
| --- | --- |
| `BA_TURN_SECRET` | Shared secret, at least 32 characters; unset means no TURN |
| `BA_TURN_HOST` | Public host name or address Devices use for TURN |
| `BA_TURN_PORT` | TURN port, default 3478 (UDP) |
| `BA_TURN_MIN_PORT`, `BA_TURN_MAX_PORT` | Relay port range, default 49160–49200 (UDP) |
| `BA_TURN_EXTERNAL_IP` | Public address when the host is behind NAT |
| `BA_TURN_TTL` | Credential lifetime in seconds, default 86400 |

The host must forward UDP 3478 and the relay range to the container; Render
does not carry UDP, so TURN needs another platform. coturn refuses to relay to
private and loopback addresses (`BA_TURN_ALLOWED_PEER_IP` overrides this for
local tests only).

## Run locally on Windows

From Git Bash:

```sh
services/reception/run.sh
```

On Windows it delegates to `run-windows.py`, which prepares a private Elixir 1.19.5
build tool with the core's pinned OTP/rebar3 and resolves locked dependencies. Nothing is installed system-wide.
Override `BA_OTP_ROOT` if needed. Subsequent runs reuse ignored build caches.
The default Reception is `ws://127.0.0.1:8765/reception` and its landing page is
`http://127.0.0.1:8765/`. `BA_RECEPTION_PORT` changes the development port.

On macOS/Linux with Elixir 1.19 and a compatible OTP installed:

```sh
bash services/reception/build.sh
bash services/reception/run.sh
```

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

`render.yaml` defines a **single** Docker web service, a generated
`SECRET_KEY_BASE` and `/health` check. The Dockerfile builds a Phoenix release.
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

## Protocol and behavior

See [RECEPTION_PROTOCOL.md](../../docs/RECEPTION_PROTOCOL.md) for the wire contract,
credentials, bounds and restart behavior. There is no public node directory on
this endpoint. Erlang cookies, external Erlang terms and arbitrary RPC never
cross the relay. WSS encrypts each client-to-Reception connection; messages are not
end-to-end encrypted from other Reception operators.

Connections authenticate ephemeral Ed25519 identities with fresh challenges.
A recipient owns per-session capability-addressed mailboxes. The Reception stamps the
sender identity and checks the destination mailbox scope. Native session workers
validate invitations and incoming member messages. No chat is stored server-side.

On socket loss clients reconnect with bounded exponential backoff, reopen their
mailboxes and resend membership observations. A Reception restart loses its routing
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
# Build the native client and shared protocol tests (OpenSound checkout).
python build.py --test
# With the private Elixir from run-windows.py --setup-only on PATH:
cd services/reception
mix test
cd ../..
python tests/Reception/release-smoke.py
```

`tests/Reception/local_reception.py` is the local Reception fixture the Session
integration tests use (`start_reception`). The TLS and public-Reception client checks
were removed with the legacy client on 2026-11-20; rebuild them on the CLI later.
The fixture locates Windows build products and the portable Elixir
cache; override `BA_TEST_ERL` / `BA_ELIXIR_ROOT` for another local runtime.
The production release also boots locally with runtime configuration and
distribution disabled (`tests/Reception/release-smoke.py`). Docker image execution was not
verified here because the Docker engine is not running; the image still needs
its Linux/Render deployment check.

## Dependency provenance

`mix.lock` and `rebar.lock` pin the server/client dependencies. Gun 2.7.0
and Cowboy retain their upstream header-validation protections. Reception uses
Hex Cowlib 2.22.0, the first release with the CVE-2026-43966 fix
([EEF advisory](https://cna.erlef.org/cves/CVE-2026-43966.html)); Cowboy 2.21.0
requires it. The Device runtime and Device Web still pin the equivalent upstream
Cowlib commit `4401b858f2229abb3ea115c60924f6c77e5f8aa3`. Check `mix hex.audit`
before deploying.
Keep dependency licenses with deployment and app bundles.
