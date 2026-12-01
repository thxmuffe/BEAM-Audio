# BEAM Audio terminology

## Sessions, Devices and privileges

A **Session** is a time-bound gathering of Devices sharing audio and voluntarily
offered resources: Devices enter and leave, and their privileges change.
**Buffee** is its retired name (2026-11-15). It survives in existing identifiers,
wire fields and older text, and is replaced only where it gets in the way.

There are no roles (2026-11-15). Everyone in a Session is a **Device**, and each
Device holds **privileges**. Chef, Guest and Owner are retired words:

| Privilege | Lets the Device |
| --- | --- |
| `grant` | Give and take back privileges, including its own; kick Devices; change Session settings. |
| `on_air` | Send sound other than its microphone to the Session, and edit Session settings. |
| `kick_everyone` | Kick one Device, or every reachable Device including itself. |

On the wire a privilege is its name (2026-11-29).

A Device that joins holds none of these. Privileges are always requested: a
Device asks, and a `grant` holder answers. A `grant` holder's own request needs
nobody else. Creating a Session is the one grant nobody approves: the creating
Device starts with all three. `grant` is the root privilege, since its holder
can give itself any other; `kick_everyone` is separate so that kicking everyone is a
deliberate step, not a security boundary against a `grant` holder.

**The invitation is the boundary (2026-11-29, PLAN 4d).** Holding the Session's
link is what lets a Device participate; every record carries its join
certificate. Privileges are conventions Devices keep, not checked by
others: a Device that holds a privilege promises so (gossip topic
`privileges`), and nobody verifies that promise. A listener plays any
publication; a Device follows a kick or a privilege change from any Device.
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
  a kick, a chat line. Observations from many authors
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
| Observation | `kick`, `kick_everyone` | asked to leave: one Device, or every Device |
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

**Manager** and **Inspector** are predefined processes. Their placement grants
no privileges. `grant` holders are deliberately trusted; there is no quorum,
external registry or special procedure for an absent one. Normal signed state
exchange applies when Devices reconnect. Do not add speculative mechanisms.

## Lifetime

**Leave** disconnects this Device. Privileges survive leaving and application
shutdown, including shutdown of every Device. A remembered `grant` holder can
reopen the same Session using the same Device identity and saved record.

**Kick** asks one Device to leave the Session; **Kick everyone** asks every
reachable Device, and this one leaves too. A kicked Device leaves, gives up its
privileges and clears its saved return intent. Kicking needs `kick_everyone`
(a `grant` holder may also Kick); the kicker's Device keeps that convention.
Nothing is ended or destroyed: the invitation link is permanent, so anyone
kicked may rejoin with it as a Device without privileges. Kick everyone is
separate from Leave. A Session with no `grant` holder online, or none at all,
continues with the privileges already given.

End, End Session, Destroy and moderator are retired words (2026-11-28) for
these actions: do not use them in UI, documentation, code or error text. The
kick request kind and the Session state after a kick are `ended`. The Device
settings key for answering rights requests is `rights_requests`.

## Technical components

| Term | Meaning |
| --- | --- |
| Reception | Authenticates Devices, introduces them and routes control messages; does not own the Session or carry audio. |
| Device Handler | Local OTP service controlling this Device's resources and Workers. |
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

The OTP application is `ba_core`; the facade is `ba_runtime`; core modules use
`ba_` and environment variables use `BA_*`. There is one runtime behaviour;
the trusted Distributed Erlang cluster and its profiles were removed (2026-11-20).

See [membership and ownership](SESSION_MEMBERSHIP.md), [clock](SESSION_TIME.md),
[names and migration](NAMING.md) and [current plan](PLAN.md).
