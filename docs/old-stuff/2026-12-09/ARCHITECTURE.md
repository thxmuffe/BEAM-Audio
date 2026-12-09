# Current architecture

BEAM Audio owns the reusable runtime, native audio, services, tooling and tests.
OpenSound owns the product UI and packaging. Core builds independently.
[Layout](CODE_LAYOUT.md) describes the working tree; [plan](PLAN.md) lists current
work and [progress](PROGRESS.md) distinguishes implementation from validation.

## Device and Session ownership

A Device has a stable local identity, settings and consent owner. Each open
invitation/gossip scope has its own local OTP supervision tree and namespace.
A Session is that namespace, not an independent actor or service. Reception sockets
are shared by URL. Closing one Session must not stop another Session's audio.
The UI and CLI submit commands through the shared Device API; they do not own
Session policy or media lifetime. An Inspector is an ordinary, visibly named Device.

Use OTP supervisors, links, monitors and process groups for local lifetimes.
Keep admission, privileges and live connection state separate. Do not persist
PIDs, sockets, media buffers or monotonic deadlines as authority.
Slow work runs outside coordinating callbacks and reports back asynchronously.

Shared dependencies use rest_for_one recovery. Registry partitions are watched
because they own registrations. ba_sessions_sup groups the coordinator and
ba_session_trees_sup with one_for_all; it rebuilds saved Session trees after a
shared dependency fails. Native owners stop before grants/groups are replaced.
External bridge/view streams rejoin publication groups after their owner restarts.
Temporary slow work is linked and monitored by its local Device owner. Results
return to that same process; shutdown cancels outstanding jobs, and a closed
scope cannot accept their late results.

## Admission and privileges

The invitation is a bearer credential and the Session boundary. Devices sign
messages; privileges are conventions their holders promise, not centrally verified.
A grant holder may give/take privileges and ask another Device to leave. Kick
allows return with the invitation; Kick everyone requires `kick_everyone`.
Ordinary Leave, disconnection and shutdown preserve identity and privileges.
Ban is distinct from Kick: peers refuse a joining Device while it is banned
in live Session gossip. Bans are not intended as permanently stored records.
The author currently persists its ban records; that retention is an implementation gap.
See [Session policy](SESSION_MEMBERSHIP.md).

Device-local permission is independent of Session privileges. Remote actions
must follow the shared request/approval path; no Session privilege silently
turns on a microphone or grants access to local resources.

## Device-to-Device transport

Reception authenticates connections, introduces contacts and routes bounded
opaque setup envelopes. It does not interpret Session rights, audio or chat.
Its transport fields and authentication domain are stable contracts.
Direct neighbour links carry Session records; native ICE/SRTP carries media.
A failed path is not a declaration that the other Device left the Session.
See [Reception](RECEPTION_PROTOCOL.md) and [implementation gaps](PLAN.md#current-gaps).

## Session gossip: the river

Devices forward accepted newer signed Session records to connected neighbours,
skipping the incoming neighbour. Newly connected neighbours exchange the live
records appropriate to their lifetimes. Device-local facts stay between direct
neighbours. Session records, addressed setup/reads and ephemeral observations
have distinct lifetimes; not every record belongs in retained history.

### Session state changes are event-driven

Routine Session state follows changes, not periodic Session-wide polling.
Silence alone does not mean a Device is dead. Transport consent checks and
bounded retries/deadlines remain separate from Session presence.

The local graph's role is a structured mirror of the actual Device state.
Owners update their fields; the graph supplies copies when requested. Remote
Devices' copies are combined only by the requester. Additional independently
maintained representations are not a design requirement.

Each Device has one supervised `ba_local_graph` process and one protected table
for its local published sections and ready connection snapshot. Open Sessions
use separate namespaces within that graph. `ba_published_state` supplies the
publication/subscription API, without per-publisher storage. Publisher monitors
remove dead owners' sections; graph failure restarts dependent publishers in
supervisor order. Operational state and transport tables stay with their owners.
Publications patch only the fields belonging to the changed section. Owner
exit removes that section's fields. The graph has no sampler or rebuild path;
requests receive the stored copy. Clock updates are pushed when readings change;
gossip counters are pushed in one-second batches by their own owner. No graph
request triggers sampling, operational-owner calls or network work.

Monitor graph requests make fresh, bounded collections. Each collection owns
its request ID and result map; previous reports cannot repopulate the next one.
Only requests flood the network. Replies are addressed back to the requester
along the request's first-arrival route, bounded by its deadline. Current graph
reports are not retained as Session history. CLI graph output and regression
checks use the same published observations and gossip transport counters.

## Audio and timing

Erlang configures and supervises streams, chooses routes and owns Session timing
policy. Native code owns capture, codecs, media transport, recovery, buffering,
resampling, mixing, metering and playback. No PCM or encoded media crosses BEAM
processes, ports or sockets; only control, timing metadata and bounded summaries do.

Continuous streams use sample positions and explicit clock mappings, including
RTP/RTCP sender reports. Arrival order does not determine presentation time.
Playback follows the shared Response time with smooth native corrections.
Software scheduling evidence does not prove physical speaker alignment.
See [engine](AUDIO_ENGINE.md), [streams](SESSION_STREAMS.md) and [time](SESSION_TIME.md).

## Working rules

One implementation per behaviour; prefer existing OTP/library mechanisms.
Preserve stable identities and established wire contracts. No Distributed Erlang
between untrusted Session Devices, arbitrary remote execution or speculative
compatibility stacks. Changes are small, with proportionate checks and explicit
validation limits. Future proposals and superseded designs live in
[old stuff](old-stuff/2026-12-07/README.md), outside the active plan.
