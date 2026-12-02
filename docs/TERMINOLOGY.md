# BEAM Audio terminology

## Sessions, Devices and privileges

A **Session** is a time-bound gathering of Devices sharing audio and voluntarily
offered resources: Devices enter and leave, and their privileges change.

There are no roles (2026-11-15). Everyone in a Session is a **Device**, and each
Device holds **privileges**. Chef, Guest and Owner are retired words:

| Privilege | Lets the Device |
| --- | --- |
| `grant` | Give and take back privileges, including its own; change Session settings. |
| `on_air` | Send sound other than its microphone to the Session, and edit Session settings. |
| `ban` | Ban a Device from the Session by its permanent ID, and Unban it. |

On the wire a privilege is its name (2026-11-29).

A Device that joins holds none of these. Privileges are always requested: a
Device asks, and a `grant` holder answers. A `grant` holder's own request needs
nobody else. Creating a Session is the one grant nobody approves: the creating
Device starts with all three. `grant` is the root privilege, since its holder
can give itself any other; `ban` is separate so that banning is a deliberate
step, not a security boundary against a `grant` holder.

**The invitation is the boundary (2026-11-29, PLAN 4d).** Holding the Session's
link is what lets a Device participate; every record carries its join
certificate. Privileges are conventions Devices keep, not checked by
others: a Device that holds a privilege promises so (gossip topic
`privileges`), and nobody verifies that promise. A listener plays any
publication; a Device follows a ban or a privilege change from any Device.
Only a Device that holds, or once held, a privilege makes such a promise, so
Devices without privileges add nothing. There is no signed policy. A returning
Device gets its privileges back from its own saved state. Accepted trade-off:
anyone holding the link could ignore the conventions until others react;
expiring links and other guards come later.

**On air** is a state, not a title. The privilege says a Device may go on air;
the Device's own user chooses when it is on air. Going off air keeps the
privilege, and is different from muting a Source that stays on air.

Session privileges say what a Device may do in the Session. **Device consent**
says what the Session may do with a Device (speaker, microphone, calibration,
computing capacity). Only that Device's own user answers consent requests; no
privilege held by anyone else can.

## Gossip: promises and observations (2026-11-28; requests 2026-12-01)

Every Device sends **records**, and gossip is made of nothing else. A record
is signed by its author and has one shape: author, subject, topic, value,
revision. Its **topic** says what it is about. Records are of two kinds, by
whom they are about:

- A **promise** is what a Device says about itself (author = subject): on
  air or off air, its name, whether it takes playback requests, whether it is
  playing, its own meter reading, what it would like. Only the Device itself can make it; its newest
  revision is in force until it makes another, however old.
- An **observation** is what a Device says of another Device or of the
  Session: whether it can reach a Device, the delay it measures, an answer,
  a ban, a chat line. Observations from many authors
  are combined, newer ones weighing more.

There is no separate request, reply or notification. Communication is one
way, so every record is already a notification: sent once, never answered
as a call. A **request** is a promise of what a Device would like (a
**wish**); its **answer** is an observation about that Device, which then
promises what follows from it.

| Kind | Topic | Means |
|---|---|---|
| Promise | `device`, `here`, `playback`, `levels` | name and playback offer, present, playing, its own meters |
| Promise | `privileges` | the privileges this Device holds |
| Promise | `publication:<source>` | this Device is on air with that Source |
| Promise | `wish:<privilege>`, `wish:session_name`, `wish:response_setting` | a request: this Device would like it |
| Observation | `privilege:<privilege>` | a `grant` holder's answer about a Device: held or not |
| Observation | `ban` | a Device banned from the Session (`banned: true`) or unbanned |
| Observation | `playback_step`, `playback_result` | a playback control asked of a Device, and its result |
| Observation | `session_name`, `response_setting` | Session settings a `grant` holder writes |
| Observation | `chat:<id>`, `response`, `kept:<topic>` | a chat line, measured delay, whether a promise was kept |

Everyone keeps every record; only the Device a record is about acts on it.
A Device that newly connects to a neighbour is greeted with the records still
in force ([the river](ARCHITECTURE.md#session-gossip-the-river)). Addressed
to one Device and kept by nobody: ICE path setup, stream setup between a
listener and a publisher, and reads of one Device's private state (Inspect).

The words follow Promise Theory (Mark Burgess): an agent can only promise its
own behaviour; others assess it by observation. Nobody promises for another
Device: a Device that vanished is concluded gone from observations, never
declared off air by someone else.

### Kept promises (2026-11-28)

One rule for every promise that other Devices act on (a publication: "my
stream can be opened"). A Device that finds such a promise not kept says so
once: an observation `kept:<promise topic>`, addressed to the author and
naming the promise's revision; finding it kept is observed too. The part of
the author that keeps that promise answers "not kept": still keeping it, it
promises again (a new revision, as SWIM refutes a suspicion); otherwise it
promises otherwise. One observation decides, by time: when the newest
observation about the current revision is "not kept" and 45 s old, the
promise has **lapsed**. Every Device then stops acting on it and cleans up
its own side; nobody deletes it or speaks for the author, and the author's
next revision revives it. 45 s is the earliest that distributed Erlang
declares a silent node down by default. A lapse ends attempts, not wishes: a
listener's subscription stays and reopens when the publisher promises again.

**Manager** placement and use of the **CLI** grant no privileges. `grant`
holders are deliberately trusted. The design uses ordinary signed state
exchange on reconnect and requires no quorum, external registry or special
procedure for absent grant holders.

## Lifetime

**Leave** disconnects this Device. Privileges survive leaving and application
shutdown, including shutdown of every Device. A remembered `grant` holder can
reopen the same Session using the same Device identity and saved record.

**Forget** drops another Device on this Device only: the direct path closes
and this run's memory lets it go. Any Device may Forget; neighbour repair may
bring a live Device back.

**Ban** keeps a Device out of the Session by its permanent Device ID until it
is unbanned (**Unban**). It needs `ban`. Every Device refuses a banned
Device's records and forgets it; the banned Device leaves, gives up its
privileges and clears its saved return intent. A ban need not be perfect: a
new Device identity gets around it, and a new invitation link moves a
Session away from trouble. Kick and Kick everyone are retired words
(2026-12-02): joining takes one tap, Take off air stops unwanted sound, and
Leave remains. A Session with no `grant` holder online, or none at all,
continues with the privileges already given.

The Devices list shows the Devices that appeared during this run, never this
Device itself.

End, End Session, Destroy and moderator are retired words (2026-11-28) for
these actions: do not use them in UI, documentation, code or error text. The
Session state of a banned Device is `ended`. The Device
settings key for answering rights requests is `rights_requests`.

## Technical components

| Term | Meaning |
| --- | --- |
| Reception | Authenticates Devices, introduces them and routes control messages; does not own the Session or carry audio. |
| Device Handler | Per-Session OTP service (`ba_session_device_handler`) controlling this Device's resources and Workers in that Session. |
| Worker | A supervised local process executing a predefined operation. |
| Computing capacity | Resources voluntarily offered by a Device. |
| Source | Stable identity of a local capture or other audio producer. |
| Stream | A Source publication/incarnation and its audio packets. |
| Subscription | Persistent intent to receive a Source, independent of a live connection. |
| Media Session | A temporary authorized transport connection. |
| Stream Handler | Erlang boundary for packet format and transport. |
| Audio Engine | Established backend executing approved audio operations. |
| Clock | Each Device reads UTC for itself (SNTP) and maps its monotonic time to it; no master. |
| Presentation Target | Independent broadcaster-assigned playback target carried by every packet. |
| Response time | Session-wide delay before scheduled playback; existing technical APIs use Playback Offset and `offset_ms`. |

The main program is `beamaudio` and its OTP application is `ba_device`:
starting it starts the Device, supervised by `ba_device_sup`.
Core modules use `ba_` and environment variables use `BA_*`. The trusted
Distributed Erlang cluster and its profiles were removed on 2026-11-20.

See [membership and ownership](SESSION_MEMBERSHIP.md), [clock](SESSION_TIME.md),
[names and migration](NAMING.md) and [current plan](PLAN.md).
