# Neighbour swaps

The exchange itself is implemented and unit tested in
[swarm_neighbour_swap](../src/Swarm/session/swarm_neighbour_swap.erl). No running
Device uses it: nothing carries its messages or opens its paths. It turns the
[offline four-party swaps](SWARM-COMPARISON.md#four-party-swaps) into messages.
Opt-in, with no coordinator.

Device i has a link to o and would rather have one to c. Candidate c has a link
to d. The swap ends with links i–c and d–o instead of i–o and c–d, so all four
keep their number of links. There is no two-party shortcut: a candidate with
room still asks a d.

## Rules

* **One swap per Device.** Taking part reserves the Device until the swap ends
  or 20 s pass on its own clock. A second request is refused.
* **One extra link.** During a swap a Device may hold one link above twice its
  target. It does not take a place from ordinary joining or repair, which
  behave as today.
* **New before old.** A Device closes its old link only after its new one
  works. When in doubt it keeps both.
* **Either end can refuse.** i and c–d must each want the change: i and d must
  get strictly closer. Refusal is a plain "no" with no reason.
* **Protected links stay:** an outside link of either end, and a link carrying
  audio. Avoided, banned and busy Devices take no part. Each Device checks its
  own links; no global check exists.

## Exchange

The messages are a new signed record, `swap`, sent over a path like today's
`neighbour` request. All carry one swap ID. Paths i–c and d–o do not exist yet
and are set up as any probe is, through Reception.

| Step | From → to | Message | The receiver checks before going on |
| ---: | --- | --- | --- |
| 1 | i | probes c | |
| 2 | i → c | `offer` {o} | Free to swap, i not a neighbour. Picks d, its farthest unprotected neighbour |
| 3 | c → d | `ask` {i, o} | Free, o not a neighbour, o strictly closer than c |
| 4 | d | probes o | |
| 5 | d → o | `ask` {i} | Free, i still a neighbour, link to i not protected |
| 6 | o → d → c → i | `yes` | Everyone is now reserved. Nothing has changed |
| 7 | i → c → d → o | `commit` | Each still holds its reservation and its new path |

On `commit`, i and c start using i–c, then d and o start using d–o. After that
o sends i `release` and closes i–o, and tells d `done`; only then does d release
c. A release is not a failure: it starts no backoff and no search.

## When it goes wrong

| What happens | Result |
| --- | --- |
| Refusal, or no `yes` within a Device's 20 s | Reservations lapse. New paths close. No link changed |
| A path to c or o cannot be set up | The Device that probed answers `no` |
| `commit` or `done` is lost part way | Some Devices keep the new link and the old. Trimming that extra link is still open |
| A participant leaves | Its neighbours repair as today |
| A release is lost | The other end sees the path close and repairs as today |

Unit tests drop each of the 12 messages in turn: no Device ends with fewer
links than it started with.

## Pacing

Only a Device with at least its target of neighbours starts a swap. One offer
at a time, after a jittered wait of a minute or more. A candidate that refused
is left alone for ten minutes, like a failed contact. Only a strictly closer
distance band counts, so measurement noise does not move links back and forth.

A swap costs two path setups through Reception, and twelve small messages.
In a large Session the pace decides the Reception load; measure it.

## Sharing a position (design only)

For ranking by physical distance. Owner's decision (2026-12-30): opt-in only.

* **One Device switch, `share_position`,** off by default and kept across
  restarts. Off means this Device sends no place and refuses no one for it.
* **A place** is a frame ID and XYZ in metres rounded to 2 m. The frame is the
  calibration map the position belongs to. Places are compared only within one
  frame; otherwise the distance is unknown, and unknown is never closer.
* **Told over a direct path only,** to the Device at its other end, and only when
  both have the switch on. It is not gossiped, stored or passed on.
* **So distance is learned after probing.** i asks c's place over the new path
  before offering, and d asks o's before agreeing. The exchange module now
  checks i's distance before it probes, and has to move that check.
* **Bands, not metres:** within 5 m, or farther. A swap needs a strictly closer
  band.
* **Where the position comes from** is the application's: the core keeps and
  shares it. Calibration is the first source. No GPS or network guess.

This switch covers neighbour choice only. The owner has decided (2026-12-30) that
calibration results should stay within the calibration group. That is not built.
Today its signed `spatial` record still reaches the whole Session
with any position set by hand and what the reference microphone heard ([calibration](protocols/calibration.md)).

## Open before building

* **How d and i know distances.** The replay gave everyone a distance to
  everyone. d needs its own distance to o and will refuse when it has none.
  [Sharing a position](#sharing-a-position-design-only) proposes the source
  ([location](NEIGHBOURHOODS.md#evidence-and-location)).
* **Which links carry audio.** Done: an application publishes the peers it uses
  through [swarm_link_use](../src/Swarm/session/swarm_link_use.erl). Audio lists
  its sources, held spares and listeners. A swap must count them as protected.
* **Mixed versions.** Offer swaps only to Devices that announced support.
* **Scale.** The replay had 60 Devices with about 11 links each.

* **Extra links.** After a lost `commit`, `done` or `release`, something must
  later trim the extra link.

Next when building: carry the messages and paths in a local opt-in Session and
compare with the replay. Keep the default off.
