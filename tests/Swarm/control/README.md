# Session checks

The integration checks here run disposable Devices: a temporary state directory, a fresh
identity, no product app and no audio hardware. They exit when done. Run them
from the BEAM-Audio root after `rebar3 compile` in the BEAM-Audio root, and after
`bash src/Apps/cli/build.sh` for the CLI checks. Unless stated otherwise, they
start their own local Reception (`../Reception/local_reception.py`).

Devices exchange everything as gossip: promises (what a Device says about
itself) and observations (what it saw), signed records sent directly between
Devices once an ICE path exists. Reception only lets a Device into the gossip:
first contact and path setup. See [design and terminology](../../../docs/DESIGN.md) and
[PLAN 4b–4c](../../../docs/PLAN.md).

CLI-specific tests and the shared CLI fixture are in `tests/Apps/control/`.

## Offline neighbourhood simulation

Run from the core root with a C++17 compiler. This standalone graph check
starts no Devices and requires no runtime build.

```sh
mkdir -p builds/test-artifacts/neighbourhood
c++ -std=c++17 -O3 tests/Swarm/control/neighbourhood.cpp -o builds/test-artifacts/neighbourhood/sim
builds/test-artifacts/neighbourhood/sim > builds/test-artifacts/neighbourhood/results.csv
builds/test-artifacts/neighbourhood/sim --contacts > builds/test-artifacts/neighbourhood/contacts.csv
```

For each of three seeds and targets 4, 6, 7, 8 and 9, every one of 10,000
vertices broadcasts once. Breadth-first search measures shortest paths
to the other 9,999 vertices. A direct path counts as one hop. Subtract
one for the number of intermediate relays. The furthest columns describe
each source's longest shortest path. The maximum is the graph diameter.

The joining model approximates swarm_neighbours admission and swarm_gossip
introductions. New arrivals try random contacts, following two introductions
per hop up to three hops, with closer callbacks first. Each join tries up to
eight contacts and retries only if still isolated. Previously joined Devices
accept up to twice the target. The model omits later repair searches.
This assumes sequential arrivals, working paths and no timing limits or
departures. Nine assumes a higher candidate cap than today's eight.
With `--contacts`, compare one branch, 4+3, 3+2+2 and independent random
contacts at target seven. The model processes branches in sequence and counts
successful admissions. Real probes can overlap, time out or be refused.
The last column counts other Devices unreachable from one surviving Device
after removing the first maximum-degree vertex, before any repair.

The fixed model instead gives every vertex exactly the requested degree via
random perfect matchings. The graph at nine extends the one at eight.
Neither model selects actual media streams or measures delay.

## Quick build verification vs. integration

Use **smoke** for short checks that a build starts and an essential flow works.
The longer scenarios below are integration checks, named for what they test.
`testall` runs both, except the slowest integration checks, which `regress-test` runs with the Session load test.

## Session load (regression level)

```sh
./scripts/regress-test 16 5      # shared VM, 5 s per step
./scripts/regress-test 16 30 --audio  # separate VMs with playback
./scripts/regress-test 100 120   # 100 Devices, 120 s a step
python3 tests/Swarm/control/session-load.py --devices 16            # after rebar3 compile and mix compile
python3 tests/Swarm/control/session-load.py --devices 1000          # no audio above 100 Devices
python3 tests/Swarm/control/session-load.py --devices 16 --loopback-ice  # same-host real UDP, no public STUN
```

Session load defaults to a shared VM at 16 or more Devices, including all
three regression sizes in the test runner. Use `--beamvm separate` for the
previous defaults or `--beamvm separate --no-audio` for a silent comparison.
The gossip load test shares a VM except in the `--debug-off` churn test,
which kills an individual Device.

Shared mode omits the audio phase. It runs the same joined, watch and
settled graph checks with a separate Monitor. Its CLI home is
`builds/intermediates/session-load-shared`. Run
`python3 tests/Swarm/control/shared-vm-integration.py` for direct reads,
leave, rejoin and restart. The chat and ban checks also use shared mode.

One real Session through `beamaudio` only; the test is the list of commands in
`session-load.py`'s docstring. A local Reception and time server
(`local_sntp.py`), a fresh test-owned `BA_CLI_HOME` (new identities and a new
Session after cleaning the previous run) and the test's settings, `session-load.config` (`BA_DEFAULT_SETTINGS`:
the broadcast is the synth's tone, so no capture permission;
`audio_output => null` renders and meters the decoded/mixed audio without
opening OS speakers). A
per-run copy sets `clock_reference` to the loopback SNTP server's actual port;
no public time-server queries are needed. Then
`monitor --createsession` starts an audio-less Monitor in a new Session,
`devices N` joins N Devices (speakers on only for audio runs), and `monitor --output graph --until`
collects the Session graph until a condition holds or `--wait` passes:

- `joined`: every Device present and reported, each with a neighbour.
- `settled`: also every Device at the neighbour target of 4 in this fixture (the runtime default is 7, fewer in a
  smaller Session: the search converged and stopped), all in one group over
  direct (UDP) links, every clock synchronized from the time server.
- `playing`: `settled`, and an open audio path from the Device on air to every
  listener; each listener's own published counters and meter show it received
  and played the tone for at least a second and measured its speaker startup.
  The [CLI checks](../../../src/Apps/cli/ba_cli_graph.erl) compare each of three
  counts against 1% of received packets. These are retry requests, late
  packets and missing frames. The last comparison uses frames over packets. Devices
  reporting who is on air must agree with the active publishers.
- `silent`: no audio streams.

After `joined`, every run checks `monitor --output graph --watch` for
missing reports. With audio (default for separate VMs up to 100 Devices), it then runs
`control --devicename device-N --onair true` (the Monitor grants `on_air`; it
returns once a stream to a neighbour is open), `--play` seconds of tone,
`playing`, off air, `silent`. Without audio, the Watch check leads straight to `settled`.
Graph steps also print cumulative gossip sent/received totals and counter
coverage. Optional `--max-gossip-sent N --max-gossip-received N` flags assert
chosen bounds after each completed graph step; `scripts/regress-test` forwards
these flags after its Device-count and timeout arguments. Caps require complete
counter coverage, are saved as JSON checks and fail the run when exceeded.
They measure cumulative traffic since runtime startup, not a rate or throttle;
there is no default cap. Counts include forwarding and duplicates, excluding
ICE/STUN and native audio (see the CLI guide for sampling limits).

Every step prints PASS or FAIL with its time, each check and the Devices that
fail it. The shared `machine_load.Sampler` runs in a background thread every
second throughout the test, including operations and waits. It prints UTC
timestamps, the actual sampling interval, host CPU/memory and the test's
process groups. Step starts and finishes have matching timestamps. Sampling
adds no one-second wait to test steps.

Console samples occupy one line with a short UTC time, host CPU/pressure,
active/compressed memory on Mac, and process RSS/CPU (`beam`, `audio`). Units,
total RAM and measurement caveats appear once in a header; `…` means a new
process needs a CPU baseline. Idle helpers such as `inet_gethost` are omitted
from the console. Full timestamps, all memory categories, actual intervals
and the detailed process groups remain in the resource/suite log.

Mac memory is labelled by native VM counter: active, inactive, wired,
compressor, file-backed and free, plus total RAM and memory pressure. These
are not additive: file-backed pages overlap active/inactive. There is no
misleading total-minus-free application-memory figure. Process memory is
summed RSS (shared pages may repeat), not physical footprint. Host CPU is
0–100% across all cores; process CPU uses 100% per fully occupied core. A new
process gets a CPU baseline before a percentage is reported.

Each step's output, the graphs included, is saved under
`builds/test-artifacts/session-load-*`. Direct runs, including `regress-test`,
also save the resource timeline and step markers there as `resources.log`.
When run through the repository runner, that runner samples the whole test
process tree and saves readings in the suite log; the nested sampler is
disabled to avoid duplicate work. Other complex tests receive the same
sampling automatically through the repository runner (`--match` selects one).
The next run first stops the previous test Devices and services, then clears
`builds/intermediates/session-load-runtime`. After an audio phase, off-air is
always attempted, including after failed checks or exceptions; a failed off-air
command triggers teardown of just the publisher and its children. The CLI
cleanup command's list-shaped reply is saved without treating it as a graph. The silent
graph is checked whenever commands return normally. At the end, also after a
failure or Ctrl-C, the test kills its Devices and stops its Reception and time
server; runtime files remain for inspection. `--keep-running` leaves the
Devices and services running instead. Runtime logs
are also copied
into each result's `runtime-logs/` directory, without identities/settings.
Use `BA_CLI_HOME="$PWD/builds/intermediates/session-load-runtime"` with the CLI
to inspect these test Devices. `beamaudio kill device --all --yes` with that environment
stops just these Devices; touching `stop-services` in that directory stops the
local fixtures. The next test performs both automatically.

The regression tone is not sent to hardware. Rebuild the native engine and
synth (`build-engine.sh`) once for null-output support; an older binary fails rather than falling back to
speakers. For playback failures compare the saved playing graph, resource log and
[CLI measurements](../../../src/Apps/cli/README.md). See the [current plan](../../../docs/PLAN.md#now).

The repository runner registers this test at 16, 100 and 1000 Devices as the
regression level: `regress-test`. A size whose Devices
need more physical memory than the host has reports UNAVAILABLE.

## Erlang probe checks

These drive `ba_session_probe.erl`, one probe per Device runtime, through
JSON lines on stdin and stdout.

| Check | What it proves |
| --- | --- |
| `session-gossip-integration.py` | Over the public Reception (`--url` for another): Device promises are gossiped on a direct ICE path, signed requests are verified, links are authorized, forged, replayed and malformed packets are refused |
| `session-membership-integration.py` | A shared invitation admits several Devices across two Receptions; Leave and rejoin; explicit grants; a Reception failure does not reach Devices; Forget is local; Leave tears down each Session runtime |
| `session-peer-admission-integration.py` | Admission without a hub: the creator delegates `grant` and goes offline, and a newcomer accepts the delegated policy through its certificate chain |
| `session-privileges-integration.py` | Requested and granted privileges, a shared `grant`, the creator's return, giving up `grant`, Ban needs `ban` and sends the banned Device away; an acquired clock continues with no `grant` holder online |
| `session-restart-integration.py` | Restart keeps the Device identity and returns to the Session; Forget stays forgotten; an explicit Join restores it |
| `session-reconnect-integration.py` | App-style startup restores the saved Session; a Device forgotten while closed returns by its link; Leave clears the return |
| `parallel-sessions-integration.py` | Two Sessions at once on one Device identity and one Reception connection; chat isolation; both restore after restart |
| `device-label-integration.py` | Two handlers on the same named hardware get distinct Device labels |

## Public CLI checks

### Audio failover

`python3 tests/Audio/control/audio-backup-integration.py` prints each listener's
upstream count and selects the first listener with two validated inputs.
It fails if none qualifies. The same listener receives every interruption,
and continuity is checked on all three. This exercises failover without
requiring universal standby coverage. The 100-Device playback check
also permits a listener with just one input. Inspect standby paths separately
for shared dependencies and cycles.

Run `python3 tests/Audio/control/audio-backup-integration.py --all-on-air --response-ms 150`
for five synthetic broadcasters with silent outputs. It checks that the
20 established paths survive adding the fifth broadcast. All 25 paths must
then advance without route changes, missing frames, late packets or playback
jumps during a four-second sample.

Append `--shared-gap` to interrupt two primaries on one listener for 80 ms.
Both should defer and keep their original routes. The two CLI calls must
start the interruptions within 25 ms of one another on the engine clock.
Compare with `--primary-switch-only --response-ms 150`, which blocks a
single primary for five seconds and requires a real promotion.

The optional Fast and Safe response checks require a controller build.
Run them through the product response fixture.

### Audio stream interruption sweep

Run `python3 tests/Audio/control/audio-backup-integration.py --stream-sweep` after
building the CLI/native engine. It starts ten isolated CLI Devices, puts one
on air and plays on the other nine at fixed 200 ms Response time. The test gets
a flat link list from `beamaudio monitor --streams`, interrupts each link for
60 ms, immediately issues the next CLI request after confirmation, and checks
all nine listeners for no additional missing frames, late packets or playback
jumps, with the same stream and continued native rendering. There is no cooldown
between faults; CLI request overhead remains between native drop windows.
The list is a snapshot: links which have already closed are skipped, and the
test requires actual dropped packets before checking every listener.

This is also the runner's `audio-backup-integration.py [stream-sweep]` case.
Artifacts include each CLI response and `stream-sweep.json` with the list,
interruptions/drop counts and playback counters. Playback uses the native null
output with real decoding/mixing/rendering, not physical speakers. Test-owned
Devices/services are cleaned up; live app Devices are untouched.

These use only the `beamaudio` CLI, the same way an agent diagnoses a real
Session ([CLI guide](../../../src/Apps/cli/README.md)). The CLI keeps user settings
and state like an app does. `cli-session-integration.py` therefore gives its test
Devices Inspect consent through their own settings files, as a user would.

Start a new check from `cli_session.py`. It runs Reception, a local time server and
the Devices in one temporary folder, and removes everything afterwards. Its docstring
shows the usual steps.

| Check | What it proves |
| --- | --- |
| `cli-smoke.py` | Two idle CLI Devices start, report and stop independently |
| `cli-api-integration.py` | Generic `call device`: method discovery, JSON and stdin arguments, Session routing, errors |
| `cli-measurements-integration.py` | Approved opt-in sampler; periodic/custom records and real send/receive metadata; paging, stop retention and Device-kill cleanup, without audio hardware |
| `cli-defaults-integration.py` | A new CLI Device takes its defaults from the master `system.device.config` (fails if it is faulty) and a saved Session from local settings; uses a made-up Session and joins nothing |
| `cli-config-integration.py` | Settings survive restarts in the shared settings file; undo history lasts only while the Device runs |
| `cli-inspect-policy-integration.py` | The target Device alone decides `beamaudio inspect logs`: Inspect Don't refuses, Always allows, Don't refuses again (auto accept off) |
| `cli-mix-level-integration.py` | The speaker's level as broadcasts join: four CLI senders whose broadcast is the synth and a listener that records its mix. With 1, 2 and 4 on air, every sender plays at one Session time. Different random tone sequences (like different music) must stay within 1.5 dB of one sender's level; the same sweep, sample-aligned (in phase, the worst case for peaks), may rise but no sample passes -0.9 dBFS. Measured 2026-12-21: with the old 1/N share, two were 2.7 dB and four 5.8 dB quieter than one; with the equal-power share, +0.3 and +0.8 dB. |
| `test_mix.py` | Compiles `mix.cpp` against `src/Audio/native/audio_engine/mixer/mix.h` and runs it, no Devices: one stream below the ceiling passes untouched; four get an equal-power half each after the ramp; four identical full-scale streams in phase are held at -1 dBFS; the limiter lets go within half a second after. |
| `cli-synth-tones-integration.py` | The sender's synth plays a random 4 s tone sequence (30-80 ms tones, 100-10000 Hz) (`synth_tones`); a null-output listener's recording (`record_speaker`) holds each tone in its own slot at the synth's -12 dBFS (within 1 dB), with no missing frames or late packets. The sequence is scheduled at a Session time and must play one Response time after it, within 1 ms. The Device measures it (`analyse_tones` starts the native analysis, which cross-correlates the recording with the synth's own samples; `analysis_result` waits for it) Then a 20-20000 Hz sweep (`synth_sweep`, `analyse_sweep`): its impulse response has one peak, one Response time after the start (within 1 ms), and every 1/3-octave band from 40 Hz to 16 kHz is within 1 dB of what was played. Fixed 200 ms Response time: Automatic settling mid-recording skips audio by design |
| `cli-clock-recovery-integration.py` | A sender whose engine clock is shifted 6 h 48 min (test hook `BA_ENGINE_TEST_HOOKS`) steps back to Session time at the next UTC reading and the listener plays again; a listener that captures nothing steps back from 140 s too (a Mac that slept with its microphone off). The Response time is fixed at 200 ms: an Automatic one reacting to the shifted readings is a different question |
| `cli-output-keep-integration.py` | With its speaker on in a live Session and nobody on air, a Device keeps its output open, silent (`output_kept` in `audio_streams`), so an iPhone in the background or an attached Bluetooth speaker does not sleep; a Device with its speaker off keeps it closed; muting closes it, unmuting opens it again |
| `cli-session-integration.py` | Create, invite and join; shared readiness; scoped Inspect with consent from user settings; the CLI sees both Devices |
| `cli-session-memory-integration.py` | Restart returns to the Session; Forget and explicit Join; the monitor's remembered Session |
| `cli-chat-lines-integration.py` | Chat through the public CLI: a 5000-byte line goes as seven gossip records and arrives whole, as one message; a `send` with `level: debug` arrives as a debug line and is not run as a command; a line over 12800 bytes is refused and nothing is sent. |
| `session-ban-integration.py` | A `ban` holder bans Devices, including the `grant` holder, but cannot change privileges; Forget is local; a banned Device that rejoins is not taken back; return after Unban; a Device without `ban` is refused |
| `desktop-web-instances-smoke.py` | Two web Devices get distinct identities and ports and stop independently |

`naming-check.py` checks this checkout alone. AVOIN runs the same check on its own files through `tests/test_naming.py`.

## What these do not show

Most control checks carry no audio. The audio recovery/sweep scenario carries
real native media and renders through the null output. Audio engine timing is
also covered by `tests/Audio/macOS/audio-engine-sync.escript`, and SRTP by
`tests/Audio/transport/`.
Clock checks use the system clock reference and fast sampling, which is software
timing evidence, not speaker alignment. Same-host runs do not show Internet path
asymmetry, NAT traversal beyond the local host, or behaviour under load.

## Neighbour baseline

From BEAM-Audio with the core and local Reception built, run

```sh
escript tests/Swarm/control/neighbour-recovery.escript
python3 tests/Swarm/control/session-load.py --devices 100 --beamvm shared --no-audio --loopback-ice --wait 90
python3 tests/Swarm/control/neighbour-baseline.py builds/test-artifacts/session-load-REPLACE
```

Use the directory printed by the load test. It replaces its previous shared
test home, so finish inspecting earlier runs first. The replay compiles the
current policy in memory and needs no services. The Python summary uses
nearest-rank percentiles across reported attempts, counts missing timings
through sample sizes and emits no Device IDs. Compare the same observation
phase and target. See [measurements and limitations](../../../docs/SWARM-COMPARISON.md).

### Spare exchange

After `rebar3 compile`, add `--spare-exchange` to the silent baseline command
to enable the experiment for the Monitor and all its Devices. Omit the flag
for the control. For a small local check run

```sh
python3 tests/Swarm/control/session-load.py --devices 16 --beamvm shared --no-audio --loopback-ice --spare-exchange
```

Look for `graph.stats.gossip_kinds.spares.received` in the settled JSON.
The pair gives sample count and signed record bytes. The fixture checks
joining and settlement. It does not force a neighbour loss.

### Neighbour repair comparison

Run from BEAM-Audio after building the core and local Reception. All three modes
use the same CLI, loopback ICE, shared silent VM, target four and temporary
homes. Counts include the Monitor. The fixture never selects an existing
Session. It stops numbered Devices in descending order, using normal CLI
shutdown, then starts the same numbered Devices again.

```sh
python3 tests/Swarm/control/neighbour-comparison.py --total 100 --keep 10 --warm 30 --rounds 4 --reverse
python3 tests/Swarm/control/neighbour-comparison.py --total 1000 --keep 10 --warm 30 --wait 180 --reverse
```

For initial formation alone run
`python3 tests/Swarm/control/neighbour-comparison.py --formation --total 100 --target 7 --rounds 2`.
This rotates control and ranked joins, with spare exchange off in both.
After timing stops it checks every numbered Device and sums the initial
queues ranked (`formations`), candidate appearances, known evidence and
ordered root changes versus each Device's original list (`roots_changed`).
It skips warm-up, shrink and regrowth.

To compare application-supplied proximity run
`python3 tests/Swarm/control/neighbour-comparison.py --proximity --total 61 --target 7 --rounds 3`.
The fixture assigns numbered Devices to five interleaved regions on a ring.
Each round reuses the numbered identities in fresh temporary homes across
three modes. Control keeps Reception order. Both ranked modes receive the
same distance bands. The full role ranks all three roots. `one_nearby`
sets the proximity role count to one, leaving the other two in ordinary
order. Use target seven for three branches. Three rounds balance run order. The 64-peer
preference limit allows 65 numbered Devices plus one unlocated Monitor.
After settlement, `locality.bands` counts mutually admitted pairs in the same,
adjacent and distant regions. `with_local` counts Devices with a same-region
neighbour. `components` gives connected component sizes without the Monitor.
One-sided reports are counted separately as `unilateral`. No GPS or physical
network latency is simulated.

Default order is exchange off (`control`), random (`spares`), then
`tman` with reliability followed by responsiveness, then `recommend` with
the same preferences plus recipient-specific recommendations. No synthetic attributes.
`--reverse` reverses the initial order. Each round rotates it by one.
`--only tman` runs just that mode. Each arm checks settlement after joining, after the warm-up,
after shrinking and after regrowth. A failed settlement ends that arm.
The harness prints the path to aggregate JSON Lines in `builds/test-artifacts`.
It removes temporary Device homes on exit.

* `elapsed_s` includes the CLI change and the subsequent settlement check.
  `change_s` is the resize duration or warm-up sleep. `check_s` includes
  graph collection, clock checks and any extra rounds. These are observation
  times. Device recovery can begin before the resize returns.
* `half_ms` and `full_ms` are the Devices' own times to half and all of their
  target neighbours, for searches begun in the phase, from the graph's
  `join_graph`. `last_change_s` is the last neighbour change anywhere, counted from
  the start of the phase. Compare these; `elapsed_s` moves in steps of a check.
* The local Reception fixture uses OTP `sys:install/2` to count handled
  commands. `lookup` and `send` include unsuccessful attempts. `other`
  includes mailbox and presence operations. Counts span each phase including
  monitoring, with a small sampling delay at the boundaries.
* `sent_bytes` sums changes in gossip transport counters for reporting
  Devices. Shrink excludes Devices that stopped. Regrowth includes new
  runtimes from zero. The snapshots are asynchronous and include monitoring.
  `spare_records` and `spare_bytes` count received signed samples before
  transport overhead. Do not add them to sent bytes. Neither measure is
  total link traffic. Missing reports prevent a complete traffic comparison.
* The fixture checks the mode on each survivor using the local CLI before
  and after shrink. The `ranking` delta counts T-Man decisions and candidate
  appearances, including repeats. `choices` counts lists of at least two.
  `first_changed` compares the first choice to the same shuffled list.
  `pair_changed` compares the unordered first two. Neither proves admission.
  `prior` holds the survivors’ cumulative counters before shrink.
  `known` counts first-hand evidence and `hints` counts suggested candidate
  appearances. Of `samples` sent, `sender_changed` differs from the same
  shuffle and `recipient_changed` differs from the same sender ranking
  without recipient history, including changes in order alone.
  `spare_probes` counts selections for probing. `spare_admissions` matches
  admissions by ID in the same search, regardless of which side initiated.
* Random peer selection and OS scheduling vary. Compare repeated rounds.
  The two counter reads are outside settlement timing. Gossip includes
  background activity across graph boundaries.

For read-only suggestions after ordinary formation use
`python3 tests/Swarm/control/neighbour-comparison.py --observe --total 61 --target 7`.
The harness reads the numbered Devices' local neighbourhood views every
ten seconds for one minute after settlement. Only aggregate observations
are saved. `repeated` counts identical swaps since the previous sample and
`sustained` since the first without interruption. `targets` counts distinct
destinations, `peak` the most proposals for one destination, `nearby`
same-region proposals and `gain` the total proposed reduction in distance
bands. Traffic and locality describe the join before observation.

Each `--observe` sample includes a `reciprocal` replay in numbered Device
order. `preferred` counts proposals strictly closer than an eligible incumbent
at both ends. `crossed` counts directed proposals where each picked the other.
`receiver_accepts` consumes recipient slots only and `preferred_admissions`
counts beneficial ones. `no_receiver_slot` includes competition. A separate
pass within the same loop counts unique `feasible_links` consuming a place
at each end, `bilateral_links` that also benefit both and greedy
`disjoint_pairs` using each endpoint at most once. Neither replay frees old
places, establishes connectivity or predicts a maximum matching.

For the first three choices use
`python3 tests/Swarm/control/neighbour-comparison.py --choices --total 61 --target 7`.
This implies `--observe` and uses NetworkX (tested with 3.6.1) only in the
offline analysis. Each sample's `choices` lists the number of offers at
that exact rank and cumulative counts through that rank. `beneficial`
counts distinct pairs passing reverse preference and receiver load checks,
`feasible` also requires free places at both ends. `greedy` processes
ranks in order, then Device numbers, keeping earlier pairs. `maximum`
recomputes a maximum-cardinality matching. Both allow at most one new
pair per Device, count crossed choices once and never release old links.
These are independent snapshot estimates. Do not sum across samples.

The same run replays [X-BOT-style neighbour swaps](neighbour_swaps.py) on each
sample (`swaps`) and saves what it needs in `snapshots.jsonl` beside the
results, so the replay can be changed and repeated without a Session:
`python3 tests/Swarm/control/neighbour_swaps.py <snapshots.jsonl>`. Its arms
and their meaning are in [the results](../../../docs/SWARM-COMPARISON.md#four-party-swaps).
Test the replay with `python3 -m unittest test_neighbour_swaps` from this folder.
