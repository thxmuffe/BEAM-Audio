# Session checks

Every check here runs disposable Devices: a temporary state directory, a fresh
identity, no product app and no audio hardware. They exit when done. Run them
from the BEAM-Audio root after `rebar3 compile` in the BEAM-Audio root, and after
`bash src/cli/build.sh` for the CLI checks. Unless stated otherwise, they
start their own local Reception (`../Reception/local_reception.py`).

Devices exchange everything as gossip: promises (what a Device says about
itself) and observations (what it saw), signed records sent directly between
Devices once an ICE path exists. Reception only lets a Device into the gossip:
first contact and path setup. See [TERMINOLOGY](../../docs/TERMINOLOGY.md) and
[PLAN 4b–4c](../../docs/PLAN.md).

## Quick build verification vs. integration

Use **smoke** for short checks that a build starts and an essential flow works.
The longer scenarios below are integration checks, named for what they test.
The repository runner includes both by default; the Session load test is the regression level (`--all`).

## Session through the CLI, checked from its graph

```sh
python3 tests/control/session_graph.py --devices 16
python3 tests/control/session_graph.py --devices 16 --audio-seconds 0   # Session only
```

The same Session as the load test below, run only through `beamaudio`, with
no test code in the Devices:

1. A local Reception and time server, a fresh `BA_CLI_HOME` (new identities,
   a new Session every run) and this test's master settings,
   `session-graph.config` (`BA_DEFAULT_SETTINGS`): the broadcast is the audio
   engine's own tone, so no capture permission is needed.
2. A Monitor Device creates the Session and plays nothing
   (`new device --createsession --enable ""`); `beamaudio devices N --enable speaker`
   joins N more.
3. `beamaudio monitor --output graph` is repeated until every Device is in the
   Session, has reported and has a neighbour, with no audio streams yet.
4. The Monitor grants `on_air` to the last Device, which switches its broadcast
   on (`audio_control`). Graphs are collected until there is an open audio path
   to every listener, each listener has received and played the tone (its own
   published speaker counters and meter) and measured its speaker startup, and
   the Session has settled: every Device has the neighbour target of 4
   (fewer only in a smaller Session), all are in one group over direct (UDP)
   links and every clock is synchronized from the local time server.
5. Off air; graphs until no streams remain. `beamaudio kill device --all` ends
   every Device and the processes it started, answering or not.

Each phase gives up after `--phase-timeout` (180 s); failures name the Devices.
The graphs are saved under `builds/test-artifacts/session-graph-*`. Not yet
covered here, still by the load test: frame traces, paused workers and packet
loss timing. Not in `run-tests.py` until it has passed at 16 and 100 Devices.

## Session load (regression level)

On macOS, `./scripts/regress-test` prepares the control runtime and local
Reception, then runs 16 Devices with a five-second limit. To choose another
size and time limit, use `./scripts/regress-test 16 30`. A third argument,
`./scripts/regress-test 5 5 10`, makes the publisher drop that percent of its
audio packets, first sends and resends alike (`BA_TEST_LOSS`), to exercise
recovery: each listener must then recover lost packets instead of keeping
re-requests within 1%, and `standby_recovered` counts packets a held standby
resent. The native audio
engine must already be built; see the audio engine build instructions below.
The command ends with PASS or FAIL and preserves the failing exit status, including
when preparation fails; detailed audio and graph failures are printed above it.
The test reports all observed failures in the current phase and stops before
the next phase. Test Device processes and temporary state are cleaned up on
success or failure; audio trace artifacts remain for inspection.
Control and audio assertions show their individual pass/fail counts; graph
phases and remaining per-Device failures are listed separately.
The test makes no audio requests of its own. Just before going off air it
reads every Device's graph snapshot; each node carries `audio`, the counters
the native engine pushes each second (output callbacks, per-speaker packets,
late packets, missing frames and jumps, per-capture sent packets and overruns)
with the Device's published meters. Audio received, tone rendered and the
publisher's sent packets are asserted from it. The on-air Monitor check compares
signed graph blocks sent by the Devices with blocks observed by the requester;
its output and `summary.json` include Device and block counts. A received block
is not necessarily an accepted or fully reassembled report: graph coverage is
asserted independently. These measurements include tracing load.

The repository runner registers this test at 16, 100 and 1000 Devices as
the regression level: `python3 scripts/run-tests.py --all` runs them after
the automatic tests; a plain run leaves them out. A size whose Devices need
more physical memory than the host has (about 70 MB each) reports
UNAVAILABLE. To run one size directly:

Use Python 3.11 or newer. After building the control runtime (`rebar3 compile`) and local Reception
(`mix compile` in `services/reception`), run from the BEAM-Audio root:

```sh
python3 tests/control/session-load.py                # 1000 Devices and the Monitor
python3 tests/control/session-load.py --devices 16   # includes distributed audio
python3 tests/control/session-load.py --devices 100  # same scenario and assertions, with 99 listeners
python3 tests/control/session-load.py --devices 16 --loopback-ice  # same-host real UDP, no public STUN
```

This starts separate real BEAM VMs, one loopback Reception and one loopback
time server (`local_sntp.py`; public time servers must not get bursts from
test Devices). One extra VM is the Monitor: an ordinary Device with no
audio, like the CLI Monitor, that creates the Session; the `--devices`
Devices then join it concurrently. Each must exchange a signed request and reply with
a discovered neighbour, and every other Device must receive a chat line from
a non-creator. Signed control exchanges may use local Reception; chat never
does. The test waits for UDP reachability separately and reports how many
Devices are reachable from the publisher at send time. It fails on a
missing join, exchange or chat delivery, or when a Device in the Session has
not read UTC from the time server at least once before teardown
(`clock_synced`, `time_server_replies`). A test-only
timestamp in each recipient's chat worker measures delivery independently of
the test's polling interval. The default chat cutoff is 10 seconds from send
(`--chat-timeout`), separate from the deadline for each setup phase
(`--phase-timeout`, 180 seconds by default). The Device run has a 44-minute
deadline; startup and cleanup are also bounded separately.
The 1000-Device run needs a suitably sized runner; Linux checks remaining
memory where available. A smaller run does not establish 1000-Device capacity.

At 16 and 100 Devices the first Device to join goes on air with the native
engine's test tone, once the Monitor has granted it `on_air`. Build the native audio engine first, or set `BA_AUDIO_ENGINE` to an
existing build. Listeners authorize speaker playback before the source goes
on air. Each phase may take `--audio-seconds` (default 30); the tone plays for
half of that, and the test prints how long the audio paths took to open.
Before going on air the Monitor starts following the Session, which
appends a frame a second (devices, graph, levels, delays, gossip statistics)
to `monitor-follow.jsonl` in the artifacts until audio stops. The on-air
phase waits on the newest frame instead of reading every Device, and that
frame's graph is `connections-on-air.json`. Each new frame prints a live
counter line, also kept in `progress-on-air.txt`: Devices reported, listeners
receiving audio (and why the others are not: no stream, two streams, no audio
yet), and this machine's CPU and memory (macOS through `top`, `vm_stat` and
`sysctl`, with its own memory pressure level; Linux through `/proc`;
compressed memory on macOS means memory is short). A second line
sums the test's own processes by kind (count, resident memory, CPU over the
last 2 s from the CPU time each used) and spans
the Devices' VM statistics (Erlang processes, VM memory, longest run queue).
The same two lines print every 5 s from the first boot (`load 35s: …`), except
while the on-air counter carries them. Behind them, every 2 s from boot,
`processes.jsonl` lists each process below the test (from `ps`), and
`<id>.vm.jsonl` holds that Device's `observer_backend:sys_info/0` counts and
memory and its five largest Erlang processes by memory (from
`observer_backend:etop_collect/1`, what `etop` shows). Each Device's log
output (level `error` and up), including an audio engine's crash report, is kept
as `<id>.log` beside its `<id>.jsonl` trace. The quiet, playing and off-air
graphs still read every Device: a read over 5 s, or one cut off by the
deadline, prints how long the Devices took to answer and how long the merge
waited and worked (the snapshots reach the merging Device in a file, not on
its stdin). It checks
that every listener opened its speaker, accepted audio and measured the
tone at native output. It also checks for a matching signed delivery promise
for each listener, paced feed requests and a maximum of two upstream workers.
Before going on air and again before going off air, the test reads each
Device's local Erlang graph and checks that it includes itself and every
recorded neighbour once. The merged graph must cover every Device and
provide an open audio path from the publisher to every listener while on air.
At both stages the test also calls the production Monitor API and requires a
complete report within 12 seconds, with a 10-second collection deadline.
It verifies one sending provider per listener and a held second connection
when another neighbour confirmed a feed.
The 1000-Device run defaults to control only.

The per-Device JSONL files contain timestamped gossip record metadata, stream
starts and stops, hold/resume transitions, native duplicate observations and
audio counter samples. The pacing check compares request submission times
and signing times, which can differ while requests wait in the gossip worker.
The summary identifies missing and repeated listen
attempts and reports stream churn within the window. The neighbour and media
maps are `neighbours.md` and `streams.md`. The Erlang probe assembles the graphs
with `ba_connection_map` before shutdown and writes the nodes, edges, endpoint
states and packet counts directly to `connections.json`. The quiet graph is
saved as `connections-quiet.json`. The two Monitor readings are saved as
`monitor-quiet.json` and `monitor-on-air.json`. Files are under
`builds/test-artifacts/session-load-audio-*` by default, or in the new directory
specified by `--audio-output`. The native output meter measures rendered sound.
On macOS and Windows the tone can be audible. Linux uses its headless output sink.

## Erlang probe checks

These drive `ba_session_probe.erl`, one probe per Device runtime, through
JSON lines on stdin and stdout.

| Check | What it proves |
| --- | --- |
| `session-gossip-integration.py` | Over the public Reception (`--url` for another): Device promises are gossiped on a direct ICE path, signed requests are verified, links are authorized, forged, replayed and malformed packets are refused |
| `session-membership-integration.py` | A shared invitation admits several Devices across two Receptions; Leave and rejoin; explicit grants; a Reception failure does not reach Devices; Forget is local; a banned Device leaves and returns after Unban; Leave tears down each Session runtime |
| `session-peer-admission-integration.py` | Admission without a hub: the creator delegates `grant` and goes offline, and a newcomer accepts the delegated policy through its certificate chain |
| `session-privileges-integration.py` | Requested and granted privileges, a shared `grant`, the creator's return, giving up `grant`, Ban needs `ban` and sends the banned Device away; an acquired clock continues with no `grant` holder online |
| `session-restart-integration.py` | Restart keeps the Device identity and returns to the Session; Forget stays forgotten; an explicit Join restores it |
| `session-reconnect-integration.py` | App-style startup restores the saved Session; a Device forgotten while closed returns by its link; Leave clears the return |
| `parallel-sessions-integration.py` | Two Sessions at once on one Device identity and one Reception connection; chat isolation; both restore after restart |
| `device-label-integration.py` | Two handlers on the same named hardware get distinct Device labels |
| `crash-chat-integration.py` | A supervised crash summary reaches a peer's chat without exception data; the Device stays in the Session |

## Public CLI checks

These use only the `beamaudio` CLI, the same way an agent diagnoses a real
Session ([CLI guide](../../src/cli/README.md)). The CLI keeps user settings
and state like an app does. `cli-session-integration.py` therefore gives its test
Devices Inspect consent through their own settings files, as a user would.

| Check | What it proves |
| --- | --- |
| `cli-smoke.py` | Two idle CLI Devices start, report and stop independently |
| `cli-api-integration.py` | Generic `call device`: method discovery, JSON and stdin arguments, Session routing, errors |
| `cli-defaults-integration.py` | A new CLI Device takes its defaults from the master `device.config` (fails if it is faulty) |
| `cli-config-integration.py` | Settings survive restarts in the shared settings file; undo history lasts only while the Device runs |
| `cli-session-integration.py` | Create, invite and join; shared readiness; scoped Inspect with consent from user settings; the CLI sees both Devices |
| `cli-session-memory-integration.py` | Restart returns to the Session; Forget and explicit Join; the monitor's remembered Session |
| `session-ban-integration.py` | A `ban` holder bans Devices, including the `grant` holder, but cannot change privileges; Forget is local; a banned Device that rejoins is not taken back; Unban; a Device without `ban` is refused |
| `desktop-web-instances-smoke.py` | Two web Devices get distinct identities and ports and stop independently |

`naming-check.py` checks that project-owned text uses current names.

## What these do not show

They carry no audio. Audio engine timing is covered by
`tests/macOS/audio-engine-sync.escript`, and SRTP by `tests/transport/`.
Clock checks use the system clock reference and fast sampling, which is software
timing evidence, not speaker alignment. Same-host runs do not show Internet path
asymmetry, NAT traversal beyond the local host, or behaviour under load.
# Timed audio window

The tone is the publisher's native capture source, started by the on-air
control. The second argument is the time in seconds for each state-change or
graph-collection deadline and for the playback wait. For example,
`./scripts/regress-test 35 5` uses five seconds for each. The Device and Monitor
graphs share each graph-collection deadline; after the on-air graphs, the test
keeps playing for the specified interval. Off-air confirmation and teardown
share one deadline. Every Device must
report zero media workers and connections; missing state is a failure. A final
graph collection has another deadline of the same length and must contain no stream
edges. These checks use published control state and graph snapshots, not an
independent enumeration of native resources. The audio measurements include
both the on-air graph collection and the requested playback interval. Use a
longer limit when the chosen Device count or host needs more time.
The on-air snapshot is retried while paths open; a portion of the collection
deadline is reserved for the Monitor graph. Standby paths are given time to
appear, without treating neighbour count alone as proof of available providers.

If a standby is missing from the graph, the test prints its snapshot edges and
later receiver changes.
Speaker startup is asserted from the playing graph: each listener's node must
carry `audio_measurements.speaker_start_ms`, measured by the Device from its
first `start_speaker` attempt to an open speaker, within the speed limit.
