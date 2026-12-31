# Problem reporting in a large Session

The first implementation is a single collector. See [usage](../src/Swarm/README.md#problem-watch).
The sections below describe the target. Today the five-minute observation
window holds counts by kind, first and last times for the whole episode and
peak delay and queue readings. Silent test Devices use load alone. Sequence
numbers count attempted reports. Silence gives no evidence about playback.
Three collectors, population estimates and per-kind timestamps remain proposals.

**No Device knows the whole Session** ([design](DESIGN.md)). Reporting must not
need a list of its Devices, ask all of them who they are, or keep one row for each.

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
[group](SWARM.md#group-delivery) and pass each other the recent reports
they can hold, a fixed number, with its repair. Any collector can then answer.

Not yet settled:

- Who collects: Devices that offer to, or ones the asker names.
- Whether a Device answering three Watches can choose one, without sending to all.
- How long a collector keeps a Device's last report.
- Whether group delivery, which repairs through one member at a time and keeps
  records as promises, suits reports that change every few seconds. Plain sends
  between the three may be simpler.

While all is well a Device need only say OK. Levels and other detail are for
knowing more about one that may not be (owner, 2026-12-31).

## Each Device sets its own pace

Owner's direction, 2026-12-31. Built for level history only: a Device holds the
last minute aside, and writes it and records for five minutes after a playback
fault, a stall, a slow runtime call, or a neighbour's flag. A listener flags the
provider whose audio failed. Stream events and reports are unchanged.

A Device that knows of nothing wrong assumes all is well, and measures, records
and reports as little as it can. No fixed rate applies to everyone.

| State | It records and reports | Entered when |
|---|---|---|
| Quiet | Errors and changes; an OK when asked | By default, and after a spell with no trouble |
| Closer look | Levels and timing too | It sees a fault itself, or a neighbour raises a flag |

A flag is a neighbour saying "something seems wrong with you, look closer", for
example a listener whose audio from that Device goes missing. It is a request,
not a command: the Device decides what to do. A flag expires, is rate limited,
and only a neighbour can raise it.

Open: what counts as trouble; how long a closer look lasts; and how much to keep
for the moments before the first fault, which a quiet Device would otherwise not
have. A small short-lived buffer in memory would cover it.

## A slice, not the whole

No asker can take everything, so the notice says **what** it wants and **how much**
it can take, such as "problems and a sample of healthy Devices, 20 reports a
second".

- A Device with problems answers first. A healthy one answers by chance, with the
  odds the notice states.
- A collector lowers the odds when too much arrives and raises them when too
  little does. It never needs to know how many Devices there are.
- The result is labelled as a sample: an estimate of how many Devices there are
  and what share has trouble, plus the details that fit. A Device that was not
  heard is unknown, never healthy and never "missing".
- When very many have problems, those are sampled too: how common a problem is
  shows, not every Device that has it.

Later, many collectors could each summarise a slice for one reader. Not designed.

## Rules

- **Consent.** A Device reports to a Watch only as its Inspect setting allows.
  Collectors see and copy what it sends, so choosing them needs the same care as
  choosing who may inspect. This is open.
- **Load.** Set by the stated budget, not by the Session's size. The budget and the
  odds' adjustment need measuring.

## Against the rule today

The "who is there?" question (`swarm:ask(devices, ...)`, every Device answers) is
behind `beamaudio list`, the device list and the report summary. The standalone graph now uses
one notice and labels reports locally. It stops on a time or row budget.
`max_devices` includes the local Device. One needs no network traffic.
Larger limits do not bound how many Devices send or how many incomplete
reports can arrive. The combined Monitor still collects its own list,
and the graph Watch still holds a row per respondent. Do not build the
problem report on these collectors.

## Steps

1. The problem report, the stated budget and the slower, worst-value sampling, to
   one asker over the existing Watch.
2. Measure at 500 Devices: how close the estimate is, traffic, and the effect on
   playback.
3. Only then, three collectors and their copies.

Stop and hold reporting if it needs changes to gossip, neighbour selection,
Session state or audio, or cannot give a useful slice within a minute.

## Tried before

Helpers that each read a part of a given Device list were built for tests and
removed: the list had to be cut up in advance, which a changing Session does not
allow, and they were not faster (60 local Devices). The code is in commit
`43eeb381`.
