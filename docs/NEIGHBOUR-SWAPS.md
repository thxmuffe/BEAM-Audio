# Neighbour swaps (design only)

A proposal. Nothing here is implemented. It turns the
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
o sends i `release` and closes i–o, and d does the same with c. A release is
not a failure: it starts no backoff and no search.

## When it goes wrong

| What happens | Result |
| --- | --- |
| Refusal, or no `yes` within a Device's 20 s | Reservations lapse. New paths close. No link changed |
| A path to c or o cannot be set up | The Device that probed answers `no` |
| `commit` is lost part way | Some Devices hold the new link and the old. An extra link with no `release` or traffic from the other end is closed when the reservation ends |
| A participant leaves | Its neighbours repair as today |
| A release is lost | The other end sees the path close and repairs as today |

Lost messages can leave an extra link or one link fewer for a while. The second
is what losing a neighbour costs today. Unit tests must drop each message of
the table in turn and check that no Device ends below where it started without
repair starting.

## Pacing

Only a Device with at least its target of neighbours starts a swap. One offer
at a time, after a jittered wait of a minute or more. A candidate that refused
is left alone for ten minutes, like a failed contact. Only a strictly closer
distance band counts, so measurement noise does not move links back and forth.

A swap costs two path setups through Reception, and about seven small messages.
In a large Session the pace decides the Reception load; measure it.

## Open before building

* **How d and i know distances.** The replay gave everyone a distance to
  everyone. d needs its own distance to o and will refuse when it has none.
  Physical location is the natural source. Devices report none today, and
  sharing even a coarse position needs consent
  ([location](NEIGHBOURHOODS.md#evidence-and-location)).
* **Which links carry audio.** Audio must tell Swarm through a generic
  interface. Required before any live swap.
* **Mixed versions.** Offer swaps only to Devices that announced support.
* **Scale.** The replay had 60 Devices with about 11 links each.

First step when building: the exchange as a pure module with those unit tests,
then a local opt-in Session compared with the replay. Keep the default off.
