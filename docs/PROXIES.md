# Proxies: a few Devices working for one

Design only, 2026-12-30. Nothing here is built.

A Device that needs something from many others asks a few helpers to each take a
part. The first job is a Session report: today the asker reads every Device
itself, three at a time (100 local Devices took 7.6 s).

## Roles

- **Asker:** wants the result, knows the Device IDs, merges and reports coverage.
- **Helper:** a direct neighbour that accepted. It reads its part and answers once.
- **Target:** a Device being read. It decides, as it does today.

A helper keeps no state after answering, elects nobody and hands work to nobody
else. There is no tree and no standing group.

## Choosing helpers

The asker offers the protocol `/beam/proxy` version 1 to its direct neighbours
([negotiation](SWARM.md#negotiated-neighbours)) and takes at most 8 that accept.
With none, it reads everything itself, as today. A helper may refuse: it does not
support the version, it is busy, or it does not allow this asker to inspect it.

## The work

One addressed request to each helper, answered on the same path:

| Field | Meaning |
| --- | --- |
| `job` | random ID of this report |
| `read` | the read to repeat, such as a summary of a time range |
| `devices` | at most 32 Device IDs, no ID given to two helpers |
| `deadline_ms` | time left, shorter than the asker's own |

A helper runs one job at a time, in one of its collection slots, and reads three
targets at a time like anyone else. It answers once with a partial summary and a
status for every assigned ID. The answer keeps to the ordinary read limit
(32 blocks of 720 bytes), so details of one Device are a separate, later read.

[Group delivery](SWARM.md#group-delivery) is not used: nobody but the asker needs
a helper's answer.

## Coverage

The asker's ID list is the measure. Each ID ends as `answered`, `refused`,
`timeout` or `not_asked`, and the report gives the counts and how many came
through helpers. IDs of a helper that refused, failed or returned nothing are
given once to another helper, else read directly while time remains. An answer
for an ID not assigned to that helper is dropped. Never report an unread Device
as fine.

## Rights

A helper gets none. A target checks two things: that it allows the **asker**, who
receives the result, and that it allows the **helper**, who sees it. Otherwise a
helper allowed by a target could pass data to someone the target refused.

This needs the asker's signed request to travel with the helper's read, naming
the job, the helper, the read and the deadline. A target refuses it when the
signature, helper or deadline does not match. An older target that does not know
it is read directly by the asker.

A helper can still report false values for its part. The asker trusts it as far
as it trusts a neighbour. Reading a few of a helper's targets directly would
catch careless errors, not a determined liar.

## Worth building?

Helpers shorten the wait and spread the asker's work. They do not reduce the
total: every target is still read, and every answer crosses the network twice.
Build only if a report of a large networked Session misses Devices within its
60 s, which the [summary change](PROGRESS.md#a-summary-answered-by-every-device--2026-12-30)
has not been tried against.

## Steps, if built

1. Partial summaries that merge into the same result as a direct report.
2. The request, limits and coverage, with all targets allowing everyone.
3. The asker's signed request, before any use outside tests.
4. Compare with direct reports: time, coverage, traffic and the helpers' load.
