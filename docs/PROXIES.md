# Proxies: a few Devices working for one

Steps 1 and 2 are built (`swarm_report_helpers`): **for tests only, and off unless
the application setting `report_helpers` is true.** A target does not yet see the
asker, so do not turn it on in a real Session. Full histories are not built.

A Device that needs something from many others asks a few helpers to each take a
part. The first job is a Session report: today the asker reads every Device
itself, three at a time (100 local Devices took 7.6 s).

## Roles

- **Asker:** wants the result, knows the Device IDs, merges and reports coverage.
- **Helper:** a direct neighbour that accepted. It reads its part and answers once.
- **Target:** a Device being read. It decides, as it does today.

A helper elects nobody and hands work to nobody else. There is no tree and no
standing group. For a summary it keeps nothing after answering; for
[full histories](#full-histories) it keeps them until the report ends.

## Choosing helpers

The asker takes up to 3 Devices it has a direct link to. A job is an ordinary read
sent to one, so no new message or negotiation is needed. A helper refuses when the
setting is off or its Inspect setting refuses this asker. An older build does not
answer. With no helper the asker reads everything itself.

## The work

| Field | Meaning |
| --- | --- |
| `read` | `help`, which asks for a summary |
| `from_ms`, `to_ms` | the time range |
| `devices` | at most 8 Device IDs, 32 bytes each: what fits in a signed request |

The asker splits all IDs into jobs and runs one per helper at a time until all are
done, so a large Session needs no special case. A helper reads three targets at a
time within 5 s and answers once with a partial summary as compressed JSON, within
the ordinary read limit (32 blocks of 720 bytes). A job is not repeated, as a
repeated read is. Details of one Device are a separate, later read.

The asker spends one of its three history slots on each job, which is why there
are at most 3 helpers. Raising that needs jobs to have a limit of their own.

[Group delivery](SWARM.md#group-delivery) is not used: nobody but the asker needs
a helper's answer.

## Coverage

The asker's ID list is the measure. Devices a helper did not return, and all of a
refused or failed job's, are read directly by the asker while time remains. They
are not handed to another helper. A part that mentions a Device outside its job is
not used at all. `coverage.through_helpers` says how many answers came that way;
`not_answered` lists the rest with their reason, as before. Never report an unread
Device as fine.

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

## Full histories

A summary is not enough to draw a Device's levels, streams and joins. All of them
together are too large to send to the asker unasked, so a helper collects and
**keeps** them, and the asker fetches what a person opens.

1. The job says `keep`. The helper reads its targets as `report --ui` does, with
   the same cursors, newest first.
2. Its answer also lists, per Device, what it holds: kind, time range, size and
   gaps. This list is the coverage.
3. Opening a Device fetches its pages from that helper, in ordinary read blocks.
   Nothing is fetched twice.
4. The asker renews the job while its report is open. A helper drops everything
   when the asker closes it, 2 minutes after the last renewal, when the Session or
   the asker's right ends, or when it restarts.

Limits: a helper keeps at most one asker's histories, at most 16 MB, in memory
only and never on disk. Over the limit it drops the oldest rows and reports the
gap. A helper that leaves takes its part with it: those Devices go to another
helper, and history that has rolled over on a target since is lost. The 16 MB and
2 minutes are guesses to be measured.

A target's consent is checked at collection, and both checks again when the asker
fetches, so withdrawing Inspect stops further copies from leaving the helper.

Seeing every graph at once still means downloading all of them to one screen.
Helpers then save collection time, not the asker's download.

## Branching, for 1,000 Devices

Not built, and not decided. Instead of one asker handing out every job, the
question spreads from neighbour to neighbour and the answers come back merged
(the echo algorithm, broadcast and convergecast):

1. A job carries a random ID, the read, the asker's signed request and the time
   left. It carries no Device list.
2. A Device takes the first job with that ID. Whoever sent it is its parent; later
   senders are told it is taken. So each Device is counted once.
3. It asks its other neighbours with less time left than it has, combines their
   parts with its own summary (`combine/1`) and answers its parent.
4. A silent branch is reported as such, never as fine. The asker compares the
   count with the Devices it knows.

It stays inside monitoring: the same addressed read, over links that already
exist. Gossip, neighbour selection, Session state and audio do not change.

Open before building:

- **Rights.** An answer passes through several Devices. A target can check the
  asker but not every Device on the way back. Without an answer to this, branching
  is for tests, or for Sessions where every member may inspect.
- **Waiting.** A read ends within 7 s. Four or five levels must share that, or a
  job needs a longer limit of its own.
- **Limits.** A Device waiting for its branches must not hold a history slot, or
  two reports at once could block each other.
- **Traffic.** Each link may carry the question once in each direction, mostly to
  hear "taken".
- **Detail.** Only summaries merge. Full histories do not get smaller; the answer
  can only say which branch holds them, and each is fetched when opened.
- **Proof.** Whether this Mac can run 1,000 silent Devices is not known.

## Or less collection

Audio never depends on reports. Monitoring is a separate problem, about 3,800
lines including the pages and CLI views, and it may be put on hold.

| Choice | Keeps | Gives up |
| --- | --- | --- |
| Direct reports, as before helpers | every report, in Sessions small enough | large Sessions |
| One level of helpers (built, off) | the same | nothing; not shown to help |
| Branching | one merged summary of a large Session | simplicity |
| One Device at a time | `inspect`, local histories, logs | Session-wide reports |
| No remote reads | logs on each Device | diagnosing from one place |

Proposed reasons to stop, for the owner to change: branching needs changes to
gossip, neighbour selection, Session state or audio; it grows past a few hundred
lines; or it cannot get an answer from nearly all of 1,000 Devices within a minute.
Then remove the helpers too and keep to one Device at a time.

## Is it worth it?

Helpers spread the asker's work. They do not reduce the total: every target is
still read, and every answer crosses the network twice. With 60 silent local
Devices they answered for 59 and the report was not faster (7.5 and 12.8 s, against
6.7 and 3.6 s without). All shared one computer, so this says little about a
network, where a helper's targets are meant to be nearer than the asker's.

## Steps

1. **Built.** Partial summaries that merge into the same result as a direct report.
2. **Built.** The request, limits and coverage, with all targets allowing everyone.
3. The asker's signed request, before any use outside tests.
4. Compare with direct reports: time, coverage, traffic and the helpers' load.
5. Full histories: keep, list, fetch and drop, after summaries have proved useful.
