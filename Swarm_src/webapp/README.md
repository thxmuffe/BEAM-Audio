# BEAM Audio Device Web service

ON AIR shows STARTING or STOPPING while capture changes, SYNCING while waiting for the Session clock and WAITING for approval. The fill follows actual capture.

Optional owner-local HTTP service for a Device's existing `swarm_device_api`.
This is an Apache-2.0 BEAM Audio component; it contains no product UI or branding.
Cowboy handles HTTP, Ranch owns connections, and an OTP supervision tree owns the
listener. It uses the same Cowboy, Ranch and patched Cowlib versions as the Reception.
The public Reception remains a separate application with a different trust
boundary and protocol; there is no duplicate custom HTTP server to maintain.

## Shared browser assets

The shared/ directory contains browser HTTP transport, Session state and navigation,
manual approvals, audio controls, sharing, Session entry,
DOM helpers, Home and Share styles and the QR generator with its MIT notice.
The standalone Main and Share shell uses the same Device header and bottom
navigation as AVOIN, with Friendly and Strict controls on Main and no links to
the product's Devices or Settings pages.
The standalone frontend in public/ has Main and Share. Run
`bash Swarm_src/webapp/build.sh` for the runtime, web service and static files.
After UI edits, `build ui` inside BEAM-Audio refreshes builds/webapp/assets.
Use the Session list to create or join, Notifications for manual approvals and
Share for a link or QR code. Run `node --test Swarm_src/webapp/test/session-entry.test.mjs`
from the core checkout to check Session entry.

## Start it

`beamaudio ui` starts the Device with this service, or adds the service to a
running Device, and opens the browser ([CLI](../cli/README.md)). The service has no
command line of its own. `bash Swarm_src/webapp/build.sh` compiles it; that needs
Erlang/OTP 28+ and rebar3.

### Private AI on Main

Open Private AI in a local `beamaudio ui` window. Use Sign in or
`/ai login chatgpt` and complete the browser prompt. Ask a question with
or without `/ai`. The answer stays in this form. It uses the selected
Session and the [CLI login and owner commands](../cli/README.md#private-ai-diagnostics).
Only serve trusted local assets. The open lab listener and preview never
offer the assistant. Restart an older CLI Device after updating the runtime.

### Run inside the Device's BEAM instance

Add this application's compiled `*/ebin` directories (including dependencies) to
the Device's code path. After starting the runtime:

```erlang
application:set_env(ba_device_web, options,
    #{assets => "/absolute/path/to/frontend", port => 8766}),
application:ensure_all_started(ba_device_web).
```

Without a `record` option, requests call `swarm_device_api:request/1` directly. Stop
the optional endpoint with `application:stop(ba_device_web)`. Its listener and
connections stop with it; it neither stops the Device nor changes audio consent.
The macOS CLI can load/start this optional application during Device startup:

```sh
scripts/cli/beamaudio new device --devicename AVOIN --web-assets /absolute/path/to/frontend
scripts/cli/beamaudio get web --devicename AVOIN
scripts/cli/beamaudio monitor --all --devicename AVOIN
```

Build the service first. `--web-port` selects its port (default 8766; 0 chooses a
free port). `get web` returns the actual local URL. This starts an idle Device;
Create/Join and the Device Handler lifecycle stay in the existing OTP runtime.
Stopping the Device stops the web service too. Native app bundles do not yet
automatically package/start this optional application. Without `assets`, the
service exposes the API without a frontend.
The application publishes its origin as `ba_device_web` application metadata and
clears it on stop. Core CLI metadata reads this optional value without importing
web-service modules, so native releases remain independent of this application.

## Browser contract

- `GET /api/session` → `{ "mode": "device" | "preview", "token": "…" }`.
- `POST /api/command`, JSON content type and `X-BEAM-Audio-Token` header → the
  existing Device command/snapshot response. Frontends poll with
  `{ "method": "snapshot" }`; the service invents no second state model.
- `GET /` serves `index.html` from the explicitly supplied asset directory.
  Only direct, non-hidden files with supported web extensions are served;
  directory traversal and arbitrary host files are not exposed.

The listener binds only to IPv4 loopback, unless the `open` option is set (the
Azure lab's Devices): then it listens on every address and accepts any Host, with
no login, still requiring a request's Origin to equal its Host. Use it only
where anyone reaching the port may control the Device. Host, Origin, Fetch-Site and a random
per-application session token protect the local browser boundary. The token is
kept out of supervisor specifications/reports. Commands are allowlisted;
stop/kill, arbitrary RPC and browser-supplied instance credentials are rejected.
Bodies are limited to 16 KiB, replies to 2 MB, and body reads to five seconds.
Managed-process metadata is reduced to its display name. Normal requests and
invitations are not logged. Static responses carry no-store, CSP, nosniff and
referrer protections. This is a local owner interface, not a public web API or a
defence against other programs already running as that OS user.

All Device policy, consent, permissions, networking and audio timing remain in
the runtime. The browser receives state and submits commands; neither HTTP nor
the frontend carries audio. Do not publish this endpoint through the Reception.

## Checks

```sh
bash Swarm_src/webapp/test.sh
```

EUnit exercises HTTP/session/asset boundaries, malformed and oversized requests
(including chunked bodies), preview isolation, the real CLI client against a
temporary socket, credential redaction, direct commands against an isolated
idle OTP Device, and listener shutdown/token renewal. Fixtures do not require
AVOIN or contact a Reception. Tests need permission to bind local TCP/Unix sockets.
Physical audio, live Session admission, Windows execution and browser acceptance
remain separate checks.

## Sessions in the web shell

The web shell uses `list_sessions`, `new_session` and `close_session`. Existing
commands carry `session` to select a local runtime tree; closing invokes Leave.
Replies to the tab-management commands echo `request_id` for asynchronous client
correlation. Native WebViews use the same shell through the local runtime bridge,
which routes these commands through `ba_sessions` too; each Session iframe
receives only snapshots for its own `session` identifier.
`session.html` may be framed only by this same loopback origin. No third-party
framing is permitted. Session workers share one Device identity and Reception
connection per URL; the service still owns no audio/membership policy.

## Windows app host (2026-11-17)

AVOIN Windows packages this service and the shared web assets, starting an
unnamed runtime VM. Its host, `os_windows_host`, starts the Device and this service
and opens an isolated Chrome/Edge process (`BA_WEB_BROWSER` names another
executable). Closing it stops the Device and flushes settings.
The browser does not inherit `BA_IDENTITY_SEED`. The Windows host keeps existing
Credential Manager keys/leases/state; Web development DPAPI slots stay separate.
The native host configures the same Windows audio binding with its packaged
helpers. No public Reception deployment is part of this migration.
