# One messaging path

PLAN item 6, before fast recovery (PLAN Next 0, owner 2026-11-29). Design
written and approved by the owner 2026-11-29; built step by step below.

> Historical plan. The live river now uses UDP forward-once delivery with no
> digests or repair. Addressed control is separate. See
> [current architecture](ARCHITECTURE.md#session-gossip-the-river).

## Goal

Everything between Devices is a gossip record (PLAN 4c). One thing is still
not: the signed link protocol, `ba_session_control` and
`ba_session_control_protocol` (about 740 lines), with its own leases,
replay windows, retired instances and hellos. This design moves what it still
carries onto gossip and the direct path, then removes it.

## What the link protocol still carries (read from the code, 2026-11-29)

| What | Messages | Users |
|---|---|---|
| Stream setup | `subscribe`, `accepted`, `rejected`, `signal.endpoint`, `signal.stream`, `state`, `close` | `ba_audio_receiver`, `ba_media_session` |
| Stream liveness | link lease: `audio_link_up`, `_renewed`, `_down`; a hello every 10 s per subscribed publisher (`maintain_links`) | `ba_audio_receiver` |
| Peer reads | `capabilities.read/reply/error`, `inspect.read/reply/error` | `ba_monitor`, `ba_device_api` (Inspector, CLI) |
| Exclusion | `exclude/1` closes the link | `ba_device_state` |

Every Session request already travels as an addressed `request:<id>`
record. The calls to `ba_session_control:session_request/2` only forward to
gossip.

## Design

### 1. Addressed records go straight to their subject

A record addressed to one Device (topic kind `device`: `path`, `request:`,
`kept:`, and `stream:` below) is today pushed to the neighbours and reaches
its subject hop by hop. That can take several Trickle rounds when the subject
is not a neighbour. A stream setup must take one hop, as it does now through
Reception. Rule: when this Device signs an addressed record, it also sends it
at once to the subject: on the direct path if connected, otherwise through
Reception. That is the same send gossip already uses.
The record is still kept and spread as now, so digests repair a lost
datagram. Nothing else changes.

### 2. Stream setup is an offer and an answer, like `path`

The `path` promise (ba_direct_path) already solves this exact problem for the
OTP layer: ICE offer and answer as two addressed promises, newest standing,
the answer naming what it answers. Stream setup becomes the same pattern
with a new topic, `stream:<source>`:

- **The listener's promise** (author = listener, subject = publisher): it
  carries `incarnation` (the publication it wants), `attempt` (random, new
  for each ICE connection), `public` (ephemeral X25519) and `ice` (its
  engine's description). It replaces `subscribe` and `signal.endpoint`. A
  new attempt is a new revision; that is the ICE restart. `null` means "no
  longer listening" and replaces `close`.
- **The publisher's answer** (author = publisher, subject = listener): it
  carries `attempt` (the one it answers), `public`, `wrapped` (the stream key,
  ECDH-wrapped as today), `ssrc`, `rate`, `position`, `packet_index` and
  `ice`. Or it carries `attempt` and `rejected` (a reason). It replaces
  `accepted`, `rejected` and `signal.stream`.
- **Pause** is already in the publication promise's offer; `state` goes.
- **Liveness belongs to the media path itself.** The engine's ICE consent
  checks stop a stream whose other side vanished (`ice_state failed` already
  ends the attempt). The `kept:publication` rule already stops retries for a
  publisher that is gone. The link lease, its renewals, the deadlines in
  every stream context and the 10 s hellos are removed.
- **The contract check stays local.** Both sides already derive the same
  contract ID (`ba_device_state:contract/3`), so the publisher compares that
  ID and needs nothing on the wire.
- **Privacy is unchanged.** Every Device in the Session can read the records,
  but the stream key travels wrapped for the listener's ephemeral key only,
  as today.
- **After a restart,** a Device's own `stream:` promises come back from
  neighbours. It withdraws them (`null`) unless it opens them again with a
  new attempt; a publisher may start a stale attempt in the meantime, and
  that attempt fails its ICE checks.

**Size risk.** A record must stay under 1090 bytes. The record's own fields
(author, join, signature and topic) take about 230 bytes, the keys and stream
fields about 120, so the ICE description gets about 700 bytes at most. A
description with many host candidates (several interfaces, IPv6) can exceed
that. The first step measures real descriptions from the Mac, iPhone and
Windows logs. If needed, the description travels as compact fields
(credentials plus at most 8 candidates, as `path` does), not as SDP text.

### 3. Inspector reads: a request record, answers in blocks

Reads return up to several kB (log chunks of 8 kB, capabilities with
metrics), which never fit one datagram. They are rare, manual and go to one
Device, so they must not be spread to the whole Session.

- **The read is a `request:<id>` record** of kind `inspect` (with its query)
  or `capabilities`. It goes through the existing pipeline, `ba_requests` and
  then `ba_device_config`, so the Inspect consent decides as it does today.
- **The answer is sent only to the requester,** in blocks that each fit one
  datagram, after CoAP block-wise transfer (RFC 7959). Each block carries the
  request ID, block number, `more` and the data, and is signed with the
  answering Device's key. Blocks are not records: they are not kept, not put
  in digests and not passed on. The requester asks again for a block it
  lacks (the same request with a block number). A read is idempotent, so
  repeating it is safe.
- This is the one kind of message besides records. It exists because a
  bulk reply to one Device is not shared state. Everything else stays
  records.
- Public facts (name, audio state) already arrive in the `device` promise.
  `capabilities` keeps only the private observations.

### 4. Exclusion

`exclude/1` today closes a link. It becomes what PLAN 4d already describes:
this Device stops acting on that Device's records and closes its direct path
and media to it. Records are still kept and passed on.

### 5. Removed at the end

`ba_session_control`, `ba_session_control_protocol` and their tests, the
`session_control` channel through Reception, the link-protocol rights
(`capabilities_read`, `stream_subscribe`) and `required/2` in `ba_requests`.
Also the pre-4d remnants that only the link used: the policy's `members`,
`defaults` and `removed`, the `revoked` and "Admission denied" states in
`ba_join`, and the Reception-readable wording in `ba_media_session`.
`SESSION_CONTROL_PROTOCOL.md` is deleted rather than rewritten.

### 6. The standard registry (the second part of PLAN 6)

`ba_session_scope` names scoped processes `{global,{ba_session,Scope,Name}}`.
`global` is for distributed nodes; this runtime is one node. It is replaced
by Elixir's `Registry` (`{via,'Elixir.Registry',{ba_registry,{Scope,Name}}}`):
a maintained, partitioned local registry that removes names when processes
exit, and Elixir is already a dependency (ex_ice, CBOR). Only `ref/1`,
`registration/1` and `whereis/1` change; the scope's tables, environment and
ancestor lookup stay. If Elixir should stay limited to protocol libraries,
`gproc` is the Erlang equivalent (one new dependency).

## Steps (Claude stops after each, owner tests and commits)

1. **Registry. Done 2026-11-29.** `ba_session_scope` on `Registry`; the
   other users of `global` names (`ba_chat`, `ba_device_config`,
   `ba_crash_notices`, `ba_session_sup`) use `ba_session_scope:all/1` and
   `name/2`. Checked: EUnit 200/200, DeviceWeb EUnit, parallel-sessions,
   crash-chat and session-kick smokes.
2. **Measure stream setup sizes. Built 2026-11-29; Mac measured, iPhone and
   Windows wait for the owner.** `ba_media_session` logs each setup message's
   size as a record ("Stream setup size: …" in `runtime.log`, notice level).
   The logging goes in step 4. The owner runs Mac, iPhone and Windows once,
   and the measurements decide compact ICE fields.
   - *This Mac (engine alone, default STUN):* ICE description 384 bytes, 4
     candidates (3 host, one of them IPv6, and 1 srflx); `signal.endpoint`
     as a record 761 bytes, `signal.stream` 871. Each candidate line is about
     60–80 bytes, so about three more candidates fit. A phone on Wi-Fi and
     mobile data with IPv6, or a TURN relay, may not fit.
   - *Mac app streaming to the iPhone (owner's build, 2026-11-29):*
     `signal.stream` 927 bytes; ICE 449 bytes, 5 candidates (4 host, 1
     srflx). Only about two more candidates fit, and a VPN, a second network
     or a relay adds that many.
   - *Decision (2026-11-29): compact fields in step 4,* whatever the iPhone
     and Windows numbers show.
   - *Compact fields:* send each candidate as compact fields
     (priority, address bytes, port, type; about 25 bytes) and rebuild the
     description lines at the receiver. That allows 8 candidates with room to
     spare, without dropping any paths.
3. **Addressed records straight to their subject. Done 2026-11-29**
   (design 1): `ba_gossip:targets/3`. Checked: EUnit 201/201, including a
   new test that a record to a non-neighbour is pushed to it once; the
   Session smokes (privileges, kick, membership, peer admission, control,
   reconnect). Those smokes have no Device outside the neighbour sample, so
   only the unit test covers the one-hop case.
4. **Stream setup as promises. Built 2026-11-29, not yet checked with
   real audio** (design 2). The link lease, hellos and the link's audio
   channel are removed in the same step, because the receiver cannot keep
   both models. As built:
   - *Two topics, not one.* The listener promises `listen:<source>` and the
     publisher answers `stream:<source>`. A single `stream:` topic would give
     both directions the same record key when two Devices listen to each
     other's `default-output`.
   - *The publisher's side always names an attempt:* the full answer, or
     `refused` (`contract`, `unavailable`, `capacity`, `transport`, or
     `closed` when it stops the stream). Only the listener uses null. A
     replaced attempt gets no "closed" answer, because the answer to the new
     attempt follows.
   - *Candidates in compact form:* the best 8 as [priority, address bytes,
     port, type], with SDP rebuilt for the engine. The Mac description took
     108 bytes instead of 384.
   - The listener starts its media worker at once. Its endpoint is the
     promise, so there is no subscribe/accept round. The worker's 15 s setup
     timeout ends an attempt that gets no answer.
   - Checked: EUnit 200/200 (new tests cover the records, compact ICE, the
     listener taking only its attempt's answer, and the publisher refusing),
     and the Session, CLI, DeviceWeb and naming smokes. **Not checked:** a
     real stream. Two local CLI Devices stopped at macOS System Audio
     Recording permission for the CLI helper, which is unrelated to this
     change. Owner check: Mac ↔ iPhone ↔ Windows audio, pause, stop,
     speaker off/on and Wi-Fi off/on. Every Device must run this build,
     because older builds set up streams over the link protocol.
5. **Inspector reads in blocks. Built 2026-11-30** (design 3): `ba_reads`.
   A read is a `request:` record of kind `read` (`capabilities` with or
   without metrics, or an `inspect` log chunk). The answer is CBOR split
   into `answer:<id>:<n>` records of at most 720 data bytes (at most 32
   blocks), signed like any record, sent only to the requester, and never
   kept or passed on. An incomplete read is asked once more after 2.5 s;
   the caller waits at most 7 s. The Inspect consent decides as before
   (`ba_inspection`).
6. **Remove the link protocol. Done 2026-11-30** (design 4 and 5):
   `ba_session_control`, `ba_session_control_protocol` and their tests, the
   `session_control` Reception type, SESSION_CONTROL_PROTOCOL.md. Requests go
   straight to `ba_gossip:request/2`; `ba_requests` validates every request
   kind itself and checks no rights. Exclusion only stops this Device acting
   on the other. The pre-4d remnants went too: the view's `policy` (members,
   defaults, removed, peers, revision, routes, until) is now session,
   invitation, join, envelope and neighbours; the `revoked` state and
   "Admission denied". The smoke harness is `ba_session_probe`, and
   `session-control-smoke` became `session-gossip-smoke`: Devices meet by
   gossip, read each other's capabilities, and refuse forged and uninvited
   records.

7. **Stream setup direct between the two Devices. Done 2026-11-30** (owner:
   it concerns two Devices only, so it is not gossip). `ba_gossip:direct/3`
   sends a signed record (topics `listen:`, `stream:`, `answer:`) only to its
   subject, on the direct path or through Reception. Neither side keeps it,
   passes it on or puts it in a digest. It is checked like any record: the
   author's signature and join certificate, its exact fields. Nothing
   repairs a lost one, so the listener sends its endpoint again every
   second until the answer for that attempt arrives. The publisher answers
   a repeated endpoint with the answer it kept, and an attempt it closed with
   `closed` again. The receiver takes only messages newer than the last from
   that Device about that source (the revision is the signing time). The
   restart concern of design 2 is gone with it: nothing comes back from
   neighbours. Checked: EUnit 174/174 (new tests: a direct record reaches
   only its subject and is kept by neither side; the listener resends until
   answered and ignores repeats and stale answers; a closed attempt is
   refused again), and the Session smokes. Not yet heard in the apps.

Fast recovery (PLAN Next 1) then builds its overlapping attempts on step 4.
The listener promises a new attempt while the old media still plays, and
the old attempt is retired when the new one connects.
