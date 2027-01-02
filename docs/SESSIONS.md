# Swarms and Sessions

Draft, 2027-01-02. It adds to the [vocabulary](DESIGN.md#vocabulary); most of
the interface is not built. Work on the [plan](PLAN.md#cheap-sessions-manager-built).

Code that does work across Devices (analysis, calibration, later DSP) is written
against a **swarm**, never against a particular Device. It says what it needs
done; whoever is in the swarm and able does it.

| Term | Has |
| --- | --- |
| Swarm | Devices, and it can be joined |
| Swarm with Reception | A swarm, and Reception to introduce Devices to it |
| Session | A swarm with Reception, and audio: session volume and response time, clock sync, audio payload between Devices |

A temporary swarm is named for its purpose: calibration swarm, collector swarm,
region swarm, proxy swarm. It has no volume, response time or clock to interfere
with. These are words for the design; code still says job and Session
(`start_job`, `swarm_jobs`, system Session).

## Words

| Term | Meaning |
| --- | --- |
| Job | A temporary, hidden swarm with one purpose, made by a Device in a Session |
| Parent | The Session a job was made from. The job uses its clock and connections |
| Asker | The Device that made the job and renews its [lease](DESIGN.md#leases-and-delegation) |
| Member | A Device in a job. It joins by choice and may leave |
| Task | A kind of work a Device already knows how to do, named in its software. A job never carries code |
| Objective | The job's one record of which task, with what settings |
| Share | A member's part of the objective, worked out from its own ID |
| Result | What a member publishes back, small enough for gossip |
| Recording | A large result, fetched on request and named in advance |

Not used: *group* (it is a swarm), *temporary Session*, *worker Session*, and
invented names for jobs (a job has only its ID).

## Interface

What task code may do, and nothing else:

| Step | Meaning | Today |
| --- | --- | --- |
| `start(task, settings, members)` | Make the swarm, invite, state the objective | `start_job` with `task` and `settings` |
| `objective()` | What to do. A joiner receives it first | said in the job; `jobs` shows its task |
| `share()` | My part. No member list and no assigning | `swarm_jobs:share/3`, used by graph collection |
| `publish(name, value)` | Say a result to the job | gossip records |
| `watch(name)` | Hear results as they arrive | gossip records |
| `open(recording)`, `read` | The same reader for a local or a remote file | not built |
| `now()` | Time on the parent Session's clock | not built |
| `end()` | Everyone leaves; processes and files go | `end_job`, or the lease lapses |

## What a task declares

The objective, in the job's gossip, holds everything a member needs to start: a
member never has to ask before working. The task also declares whether taking
part is **voluntary** or **mandatory**.

| Task | The objective says | A member then | Taking part |
| --- | --- | --- | --- |
| Graph collection | Which Devices to watch | Subscribes to them and can give the combined graphs when asked | Voluntary |
| Calibration | What each Device does and when | Waits for its time, acts, and analyses results as they arrive | Can be mandatory, for a region |

A task declares no end: the job ends and its members dispose of everything.

Starting a job and being invited need the right to give rights (`grant`), unless
the product opens the task: it names it in the `job_tasks` setting,
`Task => Module`, and each Device then joins only if `Module:admit(Task, Asker)`
says so, and takes no other task there. Calibration is to be such a task, so that
any Device can start it and each decides by its calibration permission, as today
(owner, 2027-01-02).

A member accepts or reports that it cannot. One that cannot, or stops
performing, is removed and replaced where taking part is voluntary. Where it is
mandatory there is no substitute, so the job reports who is missing and what
that spoils.

A job also declares **who may join**: what a Device must be able to do and
currently allow. Graph collection asks for nothing beyond processing.
Calibration names a selector, `audio-region`.

### Calibration in a job (a trial beside the button)

1. The user asks for it (a product's trial command), and their Device
   starts a calibration job. Any Device may: each invited one joins only if its
   calibration permission allows.
2. The members run the ordinary calibration round. Each plays, records and keeps
   time in the Session it is in; only what members tell each other goes through
   the job, whose ID is the round's.
3. Neighbours outside the job are told in the Session how long to be silent.
4. Each Device keeps and applies its own result. Positions and loudness are
   shared in the Session as after any round, so ending the job loses nothing.
5. The job ends two minutes after the round starts.

Not yet: inviting by audio-region (whoever is reachable is asked, at most seven),
replacing or reporting members who do not come, solfeggio, and the button.

Today Calibrate does all of this inside the Session.

### Regions and audio-regions (not built)

The current stand-in for implementation; to be discussed further
([plan](PLAN.md#audio-regions-stand-in-2027-01-02-not-built)).

An **audio-region** is Devices that can work acoustically together: at least one
can play and at least one can record, not necessarily the same one. It has a
global ID and may have a readable name such as "surround left"; only the ID
matches. A plain **region**, a boundary on a map, is a separate idea.

Every Session has the default audio-region **all**. A Device with a microphone or
speaker that meets the other requirements is in it without being told.

Today no Device has a region, gossip cannot be addressed to one, and neighbour
selection knows a peer's health, availability and route, not its speaker,
microphone or permissions.

## Sharing the work

For graph collection nobody divides the Devices and nothing is agreed. Each
member hashes every Device ID it hears of against the members' IDs, so one member
owns each Device. It takes its Devices up to a maximum and ignores the rest. A
member leaving or joining moves only its own share, and brief differences about
who is in the swarm mean a Device is watched twice, or missed, for a moment.

## Rules

- **One neighbour is enough.** A member has joined, and starts working, from its
  first neighbour in the swarm. It gathers more later, trying about once a
  second.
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

- Whether graph collection should also broadcast its combined graphs. Giving them
  on request is quieter, and assumed until measured otherwise.
- How large a job can be. No size is a design limit: raise it and measure until
  something breaks. The code stops at 16 invitees today. Job members know each
  other, unlike members of a large Session, which is where to watch.
