# Sessions as the building block

Draft, 2027-01-02. It adds to the [vocabulary](DESIGN.md#vocabulary); most of
the interface is not built. Work on the [plan](PLAN.md#cheap-sessions-manager-built).

Code that does work across Devices (analysis, calibration, later DSP) is written
against a **Session**, never against a particular Device. It says what it needs
done; whoever is in the Session and able does it.

## Words

| Term | Meaning |
| --- | --- |
| Session | Devices that share an invitation and what is said in it |
| Job | A temporary, hidden Session with one purpose, made by a Device in another |
| Parent | The Session a job was made from. The job uses its clock and its connections |
| Asker | The Device that made the job and renews its [lease](DESIGN.md#leases-and-delegation) |
| Member | A Device in a job. It joins by choice and may leave |
| Task | A kind of work a Device already knows how to do, named in its software. A job never carries code |
| Objective | The job's one record of which task, with what settings |
| Share | A member's part of the objective, worked out from its own ID |
| Result | What a member publishes back, small enough for gossip |
| Recording | A large result, fetched on request and named in advance |

Not used: *group* and *proxy* (a job is a Session), *worker Session*, and invented
names for jobs (a job has only its ID).

## Interface

What task code may do, and nothing else:

| Step | Meaning | Today |
| --- | --- | --- |
| `start(task, settings, members)` | Make the job, invite, state the objective | `start_job`, without task or settings |
| `objective()` | What to do. A joiner receives it first | not built |
| `share()` | My part. No member list and no assigning | not built |
| `publish(name, value)` | Say a result to the job | gossip records |
| `watch(name)` | Hear results as they arrive | gossip records |
| `open(recording)`, `read` | The same reader for a local or a remote file | not built |
| `now()` | Time on the parent Session's clock | not built; a job still runs its own |
| `end()` | Everyone leaves; processes and files go | `end_job`, or the lease lapses |

## Rules

- **Partial is normal.** Members may be missing, late or silent. A task says how
  much it needs, and gives a poorer answer from less, not none.
- **No one in charge after the start.** The asker states the objective and reads
  results. It does not hand out steps or wait for replies.
- **Structure does the cleaning.** What a task starts runs under the job's
  supervisor, and what it writes goes in the job's folder.
- **Audio stays native.** A task configures the audio engine; samples and
  packets never pass through Erlang.
- **Network time is real.** Members are tens of milliseconds apart or more. This
  fits analysis, mixing and spatial rendering, not feedback between Devices
  within one audio block.

## Open

- What a task declares: its name, settings, results and the least members it can use.
- Whether a member may accept some tasks and refuse others.
- Job members know each other, unlike members of a large Session. How large a
  job may be before that stops being acceptable (16 invitees today).
