# BEAM Audio protocols

See the [communication draft](COMMUNICATION.md) for the current topic map,
revision rules and proposed Device interface. This companion to
[DESIGN.md](DESIGN.md) describes the implementation. The frame and graph
collection sections were reviewed on 2026-12-16. Other sections retain the
2026-12-09 baseline. Check the source before treating this as a specification.

The steps of each protocol, who sends what, one page each:
[joining a Session](protocols/joining.md),
[stream setup](protocols/stream-setup.md) and
[the calibration round](protocols/calibration.md).

## 1. Neighbour link messages

A message between neighbours is built in layers.

1. **Transport.** One datagram over the ICE direct path, at most 1,200 bytes. A message that
   would not fit cannot use that datagram. Ordinary gossip fanout stays
   on connected neighbour paths. See the addressed control exceptions below.
2. **Seal.** The datagram is a COSE_Encrypt0 object (ChaCha20/Poly1305) under the Session's
   envelope key. Its external AAD is `beamaudio-gossip/v1:` plus the Session ID, which binds it
   to the Session. Everything below is hidden from Reception and from anyone without the link.
3. **Frame.** The sealed content is a CBOR map with a `kind` and a `record` (the `relay` wrapper uses `message` instead).

| `kind` | Extra fields | Use |
| --- | --- | --- |
| `river` | | A signed record for Session-wide forwarding |
| `neighbour` | | Direct admission, playback state or one-shot departure (`here=false`) |
| `digest` | | 16-byte digest of retained records eligible for repair |
| `offer` | | Up to 64 record fingerprints after a digest mismatch |
| `want` | | Up to eight missing fingerprints to replay as `river` records |
| `announce` | | Up to 64 fingerprints in place of full records. A receiver can request a missing record with `want`. |
| `prune` | | Up to 32 author keys. Ask this neighbour to send announcements for eligible records from these authors. |
| `fold` | | A CBOR delay summary of at most 256 bytes sent towards the delay Watch requester. |
| `introduce` | `hops` | A neighbour search spread to others: at most 3 hops, 2 neighbours each time, within 250 ms of the record's time; a Device remembers up to 64 |
| `control` | | An addressed record: reads, answers, stream setup |
| `relay` | `to` (Device key), `message` (an inner `control` frame) | A neighbour carries an addressed record onward to a Device it is not linked to |

4. **Record.** The [gossip receiver](../Swarm_src/session/gossip/swarm_gossip_receive.erl) accepts
   `digest`, `offer`, `want`, `announce`, `prune` and `fold` only from connected,
   unbanned direct peers. These sealed frames carry binary data in `record`
   without a separate record signature. For the other frames,
   the signed record is a COSE_Sign1 object (EdDSA, protected header algorithm -8). Its external AAD is `beamaudio-gossip-record/v4:`
   plus the Session ID. Its payload is a CBOR map with `author` (the 32-byte Ed25519 key), `join`
   (the 64-byte join certificate), `topic` (text, at most 160 bytes), `value`, `revision` and,
   for topics addressed to a Device, `subject` (32 bytes). IDs travel as raw bytes and are shown
   as hex in code and logs. A signed record is at most 1,090 bytes, so the sealed frame stays
   within one datagram.

Through Reception the same sealed bytes travel base64-encoded in a `session_gossip` envelope of at
most 32,768 bytes. Reception cannot read them.

## 2. Keys and the join certificate

Everything comes from the link's 128-bit secret and the Device's own key.

| Item | How it is made | Used for |
| --- | --- | --- |
| Device key | Ed25519, from a 32-byte seed the launcher supplies (`BA_IDENTITY_SEED`); the seed stays in the platform keychain | Signing records; Reception authentication |
| Session ID | First 16 bytes of SHA-256 over the creator's key and the nonce | Naming the Session; binding signatures and seals to it |
| Invitation key | Ed25519 key pair from SHA-256(`beamaudio-session-invitation-key/v1:` + secret) | Anyone with the link can derive it |
| Join certificate | The invitation key's signature over `beamaudio-session-join/v1:` + Session ID + Device ID (64 bytes) | Proving the author holds the link; carried in every record |
| Envelope key | SHA-256(`beamaudio-session-envelope/v1:` + secret), 32 bytes | Sealing Session messages; Reception does not have it |
| Mailbox ID | First 16 bytes of SHA-256(`beamaudio-session-mailbox/v1:` + secret) | The name Devices meet under at Reception |

A Device checks every record's signature against its author's key and its join certificate
against the Session's public invitation key. This proves the author holds the link. It does
not prove any right.

## 3. Rights and Session settings

- **Rights.** There are three: `grant` (give and take rights, change Session settings), `on_air`
  (publish system audio; a microphone needs only the Device's own consent) and `ban`. The
  creator holds all three, and creating a Session is the one grant nobody gives.
- **How a right is held.** Every Device promises the rights it holds in its `privileges` record.
  Nobody checks the promise.
- **How a right is given.** A Device that wants a right promises a `wish:<right>`. A grant holder
  answers with `privilege:<right>` (held, or declined, or taken back), according to its own
  setting: Always, Ask or No. A wish stays open until answered. The Device follows the newest
  answer about itself.
- **Session settings.** Two exist: `session_name` (1 to 128 bytes of text) and `response_setting`
  (the Response time, section 5). A setting is a Session record; the newest revision from any
  author stands. Writing the name takes `grant`, the Response time `on_air` or `grant`.
  One Device writes Automatic's changes: grant holders come first, then `on_air` holders,
  each by lowest Device ID. It gossips `watch_delay` while it does; the record lives one minute,
  and the next Device takes over when it ends.
- **Ban.** A holder of `ban` writes a `ban` record about a Device. The newest record from any
  author stands, every Device refuses a banned Device's records, and the banned Device leaves
  and forgets the link. How Kick and Ban should work is to be designed.

## 4. Reception boundary

Ordinary gossip travels over neighbour ICE paths. A selected TURN path
uses a TURN server for datagrams. Reception supplies signalling and TURN
credentials separately. It never carries the audio stream.

The current implementation uses Reception for ICE setup and as a fallback
for addressed control. After a direct send fails, setup in progress, no
available relay neighbour or an oversized relay envelope can cause a
Reception send even without TURN. Collection replies follow their return
route without that fallback. See [the sender](../Swarm_src/session/gossip/swarm_gossip_send.erl).
The join-only design below would narrow this further.

Connect to `/reception` over an authenticated WebSocket. The service challenges
the Device's Ed25519 connection identity; the signature uses the established
`beamaudio-reception/v1:` authentication domain. Reconnecting does not require
a new permanent Device identity. Keep wire names stable across product changes.

Authenticated Devices open capability-addressed mailboxes with an opaque
`session` scope. They can look up matching advertisements, watch connection
observations and send bounded opaque envelopes. The server stamps the sender;
client code validates Session admission and signed contents. There is no
server-owned Session membership, privilege policy, chat history or audio engine.

Lookup samples only mailbox owners with live authenticated connection processes;
disconnected advertisements never consume its eight-contact sample. An
introduction still does not prove Device-to-Device reachability or admission.
New authenticated connections clear prior mailbox/watch registrations; clients reopen them.
Delivery is live/best-effort, with no durable application queue or exactly-once
acknowledgement. Media never travels through this WebSocket protocol.

The current source of exact operations/bounds is
[ba_reception_sessions](../services/reception/src/ba_reception_sessions.erl)
and the [service guide](../services/reception/README.md). Client integration is
in Swarm_src/network/reception. Ordinary client features must not require changing
the public service or making it interpret application messages.

### Connection cost and the TURN relay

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
Reception can instead fetch credentials from Cloudflare's relay (off by default);
see the [service guide](../services/reception/README.md#turn-relay). The `turn`
message is the same, so Devices need no change.

### Proposal: Reception only for joining (not implemented)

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

## 5. Timers and deadlines

This reference describes the current implementation, not a guarantee of how
quickly a Device or network will respond. A timeout is a maximum wait, not a
delay imposed on successful work. Times are milliseconds unless stated.
Configuration and code are authoritative; values whose original selection is
not explained in the code or design are marked **rationale unrecorded**.

### Neighbour discovery

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Search duration | 20 s | A search collects neighbours until the target is met or its deadline expires. The first accepted neighbour can be used immediately. The exact value's rationale is unrecorded. |
| Initial join | 1 s | At target seven with at least three candidates, probe three random contacts together. Separate introduction IDs limit their additional callbacks to 2, 1 and 1. All admission requests use the same search ID. The split expires even if a branch is slow. |
| Sequential contact window | 1 s | Spare contacts and repairs use individual probes. Progress while collecting extends the window. If the split exhausts the contact list, a connected root can introduce more candidates without quotas. |
| Failed contact memory | 10 min | Try up to 256 recently failed contacts last. Reconnecting to Reception clears this list. |
| Gossip repair | 10 s | Rotate through connected neighbours, comparing one inventory per tick after a randomized initial delay. Exclude expired and transient records. |
| Request repeat | 1 s | Repeat pending neighbour requests while the search is active. Exact value's rationale is unrecorded. |
| New search backoff | 5 s initially, doubling to 60 s | Avoid continuous searching below target; accepting a neighbour resets the backoff. Exact bounds' rationale is unrecorded. |
| Pending direct path | 12 s | Bounds a pending path attempt. Exact value's rationale is unrecorded. |
| Introduction spread | 250 ms | Spreads introduction forwarding; exact value's rationale is unrecorded. |
| Reception lookup | 3 s | Bounds one lookup response. Exact value's rationale is unrecorded. |
| Reception connection | 5 s DNS/connect/TLS; 10 s handshake | Bound connection setup; retries use exponential backoff from 500 ms to 10 s plus up to 250 ms jitter. See [Reception boundary](#4-reception-boundary). |

Source: [neighbour discovery](../Swarm_src/session/ba_neighbours.erl),
[direct path](../Swarm_src/network/swarm_direct_path.erl),
[gossip](../Swarm_src/session/gossip/swarm_gossip.erl), and
[Reception connection](../Swarm_src/network/reception/ba_reception_connection.erl).

### Reads and graph collection

Relays and responders retain the first incoming hop of each verified peer
read in a [private route table](SWARM-ROUTING.md#expiry-and-cleanup).
Each answer block must have a live matching route. Only a verified legacy
request with different topic and payload IDs allows addressed fallback.
Collection questions and watches retain their own routing rules.

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Signed Device read | Retry once after 2.5 s; maximum 7 s | Bounds waiting for a signed capabilities or diagnostic answer. Exact values' rationale is unrecorded. A caller may use a shorter deadline. |
| One-shot collection | 2 s idle, 10 s maximum by default | Collect Session answers within a bounded window. Caller can set the maximum up to 120 s. Exact defaults' rationale is unrecorded. |
| Spread of collection answers | Random, up to Devices × packets / 400 per second, at most half the time left | Keeps the answers of a large Session from overflowing the asker, which processes 800 a second. A Device counts the Devices whose Session messages it has heard, so nothing is spread in roughly the first half minute after a mass join. A Watch spreads its reports by itself. |
| One-shot graph | CLI default 10 s, maximum 120 s | A plain CLI read uses the full window. Incomplete results are allowed. An idle gap between blocks does not end a graph collection. |
| Graph with `--until` | Up to 10 s per graph collection | A round can finish early when all neighbours named in the reports have reported. The CLI repeats rounds until the requested condition holds or the wait expires. |
| Graph Watch | CLI and web UI request 5 s reports with leases of 10 s and 30 s respectively | The asker keeps the latest report per Device and renews while readers keep asking. Reading more often does not trigger a new report each time. |

Coverage describes known Devices. A complete view of a connected component
can miss a separate component. See [Device reads](../Swarm_src/session/requests/swarm_reads.erl),
[collection](../Swarm_src/session/requests/swarm_collection.erl),
[graph assembly](../Audio_src/streams/ba_connection_map.erl) and
[Watches](../Swarm_src/session/requests/swarm_watch.erl).

### Audio setup and teardown

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Feed request spacing | 500 ms | Spaces requests to neighbours; the listener seeks up to two upstream providers. See [audio design](DESIGN.md). |
| Feed search retry | 2 s | Repeats discovery while seeking a provider. Exact value's rationale is unrecorded. |
| Stream setup | 15 s | Stops a media worker that has not opened. Exact value's rationale is unrecorded. |
| Stream signalling repeat | 1 s | Repeats stream setup signalling until answered. Exact value's rationale is unrecorded. |
| Capture stop | Up to 2 s | Waits for the native engine to confirm capture stopped before withdrawing the publication. Exact value's rationale is unrecorded. |
| Native stream cleanup | Up to 1 s per disconnect or speaker-stop command | Bounds each native cleanup request; multiple commands can be necessary. Exact value's rationale is unrecorded. |
| Promise lapse | 45 s after an unanswered not-kept observation | Failure recovery for a suspected unkept promise. The code relates this to distributed Erlang's earliest node-down detection; it is not the normal off-air delay. |

Normal off-air propagation sends an updated publication as soon as the source
is withdrawn; receivers act when they receive it. Network delivery, queued
work and native commands can still delay teardown. Sources:
[stream host](../Audio_src/streams/ba_stream_host.erl) and [builder](../Audio_src/streams/ba_stream_builder.erl),
[media session](../Audio_src/io/ba_media_session.erl),
[capture](../Audio_src/io/ba_audio_capture.erl), and
[gossip](../Swarm_src/session/gossip/swarm_gossip.erl).

### Regression time limit

`./scripts/regress-test DEVICE_COUNT SECONDS` gives each `beamaudio` step
SECONDS: a command's `--timeout`, and the `--wait` within which
`monitor --output graph --until` must see its condition (it collects again
each second until then). The limit is a test criterion, not a replacement for
the runtime timers above. See [regression usage](../Swarm_tests/control/README.md).

### Stall reporting

These are not deadlines the system waits for. They are the limits above which
[ba_stall](../Swarm_src/base/ba_stall.erl) writes a debug line in chat, so a stall in Erlang, the
engine or the page can be told apart (added 2026-12-10; thresholds are first guesses to
be revised from phone measurements).

| Measured | Reported when | Purpose and evidence |
| --- | --- | --- |
| Erlang timer (100 ms tick) | Fires 250 ms or more late | Every Erlang process waited; the iPhone runs one scheduler. |
| Erlang process or garbage collection | Runs 250 ms or more without a break | Names the registered process or its module, never its data. |
| Speaker callbacks (engine) | Longest gap since the last report is 60 ms or more | Callbacks are normally 5–25 ms apart; a longer gap is audible. |
| Packet thread turns (engine) | Longest gap since the last report is 100 ms or more | The loop wakes at least every 2 ms; decode and receive wait while it is away. |
| Engine report | Waited 100 ms or more for the packet thread | The once-a-second report runs on the packet thread; a long wait shows that thread was blocked. |

The engine measures the gaps itself and sends them with its once-a-second connection
report. [session.h](../Audio_src/native/audio_engine/engine/session.h) holds the counters.

### Candidates for measurement

To prove coverage of a specific test population, compare completed reports
with the expected Device IDs. The general Monitor does not have an authoritative full membership
list; count alone can falsely declare completion. A bounded collection with an
explicit expected set is a candidate for the regression and other callers that
have that information. Measure signed read attempts, contact progress, off-air
delivery and native cleanup before changing their runtime deadlines.
The stall limits above are the first of these to be measured on a phone.
