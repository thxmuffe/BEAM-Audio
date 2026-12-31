# Problem reporting in a large Session

Design only, 2026-12-31. Nothing here is built.

The question to answer with 500 Devices: **how is everyone doing?** Problems
matter; long curves of good values do not. Audio never depends on any of this. No
new overlay, and no change to gossip, neighbour selection, Session state or
audio. If it gets hard, putting Session-wide reporting on hold is an accepted
outcome.

## What exists

The [Watch](../src/Swarm/session/requests/swarm_watch.erl) is a standing notice,
"report until this expires". It is gossiped, renewed only while someone asks,
reaches Devices that join later, and has each Device report every 5 to 60 s,
spread over the interval. Answers go back the way the notice came. It answers one
asker, with the whole graph report. It is not divided among anyone, so there is no
list of Devices to cut up.

## Problem report

A new, small report that a Watch can ask for instead of the graph:

| Part | Content |
| --- | --- |
| Health | fine or not, and the worst values since the last report |
| Problems | each kind of exception or error, when it was first and last seen, how often |
| Sequence | a number, so a lost report shows |

No level or meter curves. A report has a fixed maximum size; what does not fit is
counted.

- **Sampling.** For reporting, one value every 2 s is enough (the owner's figure:
  2 to 5 s). It keeps the worst reading in between, so a short fault is not lost.
- **Errors.** The first occurrence is recorded at once, repeats only counted.
- **Detail.** A Device keeps its own histories and logs. They are read from one
  Device when a person opens it, as `inspect` does now.

## Collectors

Three Devices collect. Each publishes its own Watch, so reports have a way back to
it. A reporting Device sends to **one** of them, chosen by its Device ID, and
moves to another when that one's notice lapses. The collectors form a
[group](SWARM.md#group-delivery) and pass each other the latest report per
Device, with its repair. Any collector can then answer.

Not yet settled:

- Who collects: Devices that offer to, or ones the asker names.
- Whether a Device answering three Watches can choose one, without sending to all.
- How long a collector keeps a silent Device's last report.
- Whether group delivery, which repairs through one member at a time and keeps
  records as promises, suits reports that change every few seconds. Plain sends
  between the three may be simpler.

## Rules

- **A Device that does not report is missing, never healthy.** Collectors compare
  reports with the Devices they know, and say that this list is partial.
- **Consent.** A Device reports to a Watch only as its Inspect setting allows.
  Collectors see and copy what it sends, so choosing them needs the same care as
  choosing who may inspect. This is open.
- **Load, estimated.** 500 Devices every 5 s is 100 reports a second, about a third
  to each collector, and every collector ends up holding all of them. At 500 bytes
  that is some 50 kB/s. Measure it.

## Steps

1. The problem report and the slower, worst-value sampling, to one asker over the
   existing Watch.
2. Measure at 500 Devices: coverage, traffic, and the effect on playback.
3. Only then, three collectors and their copies.

Stop and hold reporting if it needs changes to gossip, neighbour selection,
Session state or audio, or cannot hear from nearly all Devices within a minute.

## Tried before

Helpers that each read a part of a given Device list were built for tests and
removed: the list had to be cut up in advance, which a changing Session does not
allow, and they were not faster (60 local Devices). The code is in commit
`43eeb381`.
