# Current implementation and validation

## Code cleanup review planned — 2026-12-07

Read architecture/layout docs, source/build trees, Session ownership modules,
native recovery, Apple network watchers and current diagnostic helpers. Added
an ordered review plan to PLAN: reconcile design documents, identify leftovers,
review OTP ownership, consolidate equivalent mechanisms, check media/control
boundaries, then consider module/layout and core/product boundaries.

Initial evidence: workspace layout guidance differs from the intentional
2026-11-29 CODE_LAYOUT; CODE_LAYOUT still lists the removed ba_monitor_stream;
Apple network watching and local/Azure host resource reading have duplication
worth evaluating. These observations are not a completed dead-code or security
audit. History/callers and platform constraints must establish whether each
candidate is obsolete or intentional. No implementation changed, tests run,
build performed or service deployed for this planning request.

## Compact resource output — 2026-12-07

Each sample now has one console line, a short UTC time, concise host metrics
and process labels (`beam`/`audio`). Units, total RAM and RSS/CPU caveats are
printed once. CPU baselines use `…`; idle helpers are hidden on the console.
The same sample retains full timestamps, memory categories, interval and
process details in resource/suite logs, using separate console/log callbacks
in the shared sampler. No extra measurements or second sampler were added.

Validation: eight resource tests and five runner tests pass, including
compact/full output separation, one-time header and idle-helper filtering.
No application regression or platform deployment was run for this formatting
change.

## Shared local test resource sampler and clear memory labels — 2026-12-07

Corrected the earlier scope misunderstanding: the owner's screenshot was
local `regress-test`, not Azure. `tests/control/machine_load.py` now owns a
single reusable background sampler. The repository runner attaches it to
every suite's process tree and copies its readings into console output and
the suite log. Direct Session load/regress-test runs use the same context
manager, with a resource log and timestamped step boundaries. An inherited
runner marker suppresses the nested sampler. Test steps no longer wait for
`top` or measure only at operation boundaries.

Host CPU comes from interval deltas (Mach counters on Mac, `/proc/stat` on
Linux, GetSystemTimes on Windows). Mac RAM now has named VM categories and
pressure instead of total RAM minus free pages; overlapping file-backed
pages are documented. Process memory is labelled summed RSS, which can count
shared pages repeatedly; process CPU is per core and waits for a new process's
baseline. Linux reports available/cached memory; Windows host memory uses
GlobalMemoryStatusEx (no process-group metrics there).

Validation: seven resource unit checks and five runner checks pass, including
background activity during a wait, shutdown, no nested duplicates, output/log
capture with unchanged test exit status, CPU deltas/wrap and memory labels.
A read-only two-sample macOS run outside the sandbox showed 1.00/1.01-second
intervals with host CPU 19/28%, named memory counters, pressure and process
RSS. Restricted `ps`/`sysctl` access inside the sandbox produced explicit
unavailable messages. Linux/Windows native paths and full application
regressions were not run. Earlier Azure sampler changes remain separate.

## Continuous lab VM CPU and memory diagnostics — 2026-12-07

Added `ba-lab-resources.service`, a separate sampling process on each test VM,
independent of Device start/stop or memory-admission waits. It records CPU
counter deltas and memory usage each second, with UTC timestamps and actual
interval lengths. Every sample goes to the systemd journal; an atomically
replaced file retains the latest 60 samples. `--status` prints that timeline,
duration-weighted average CPU, peak CPU and peak memory. Old samples are
trimmed if needed to fit Azure Run Command output, preserving Device status.
Controller commands and lab-host start/stop operations log start/finish times.

Release packaging and new-VM setup cover both VM modes; the existing updater
installs the sampler for one-Device VMs only (multi-Device update remains
unsupported). Older releases still work without the background sampler and
status explicitly reports absent samples. No release built, deployed or live
VM modified. Local validation covers the sampling loop, bounded history,
atomic publication, weighted summaries and compressed output limits, alongside
existing status tests; shell syntax and lab-host unit checks also run.

## Azure post-placement diagnostics — 2026-12-07

Every `--devices N` operation now ends with the Device list first and VM status
last, including zero and unchanged counts. Placement failures still attempt
both diagnostics and retain the original error; a list failure does not skip
status. Preview output explicitly labels diagnostics as current state.

Status now includes a one-second host CPU busy sample, 1/5/15-minute load
averages and logical CPU count. The controller sends a read-only Python probe
through the existing Azure Run Command request, so existing VMs need no new
Device release. Both multi-Device and one-Device VM modes are supported.

Validation: seven focused local tests for diagnostic order/failures, both VM
modes, Linux CPU accounting and the compressed status protocol. No Azure
operation or live VM validation was performed; no iPhone code changed here.

## iPhone neighbour drops, new diagnostic evidence — 2026-12-07

Fresh five-second list through OpenSound reached 12 Azure Devices and two Macs,
but no iPhone. A full phone runtime-log transfer began returning a flood of
older `udp_error/enotconn` warnings, then timed out; the CLI removed its partial
output. A small direct read through OpenSound also timed out. A temporary named
Inspector subsequently retrieved file metadata and the last 8 KiB through the
signed log-read API; it was stopped after inspection.

The new fields are active on the phone. At 01:32:35, 01:33:17 and 01:33:20
Helsinki time, `Network changed:` records explicitly say
`path_changed_without_visible_property_change`. Both previous/current maps
are identical: satisfied, uses Wi-Fi on en0, IPv4/DNS true, IPv6 false,
expensive/constrained false, same available interfaces and Apple description.
The description lists cellular as an opportunistic fallback, not the current
used interface. Each event immediately restarts direct paths and Reception;
the log then records failed neighbours and setup expiry. These samples do not
show a switch from Wi-Fi to cellular.

The host still triggers reconnection on any unequal NWPath; logging was added
without changing that policy. Evidence points to an overly broad restart
trigger. Identical logged properties do not prove all underlying route/address
state is identical; inspect connectivity-relevant properties before choosing
a filter. No implementation change or phone deployment in this investigation.
Evidence: `/private/tmp/iphone-drops-latest-tail.log`,
`/private/tmp/iphone-drops-log-{metadata,tail-response}.json` and
`/private/tmp/iphone-drops-devices.json`.

## Fresh Session graph and Monitor collections — 2026-12-07

Removed the retained-report subscription: `ba_monitor_stream`, its supervisor
child, `monitor_interest`/`monitor_report` topics and delivery hooks, and the
cached `ba_connection_map:reported/2` projection. Graphs and Monitor refreshes
use the existing bounded Quiescence request/answer protocol with a new request
ID and collector map each time. Prior request blocks cannot populate a later
collection. Old subscription records are no longer accepted by updated peers.
Chats, publications, identities and privileges retain their existing lifetimes.

Monitor rows now include only current responders plus the local Device, with
no remembered timeout rows or extra rows revived by old meter readings. Removed
the stale-row age filter and its obsolete tests. CLI monitoring collects for
up to five seconds and pauses five seconds between collections by default;
`--interval` changes that pause. Explicit graph `--wait` behavior is preserved.
The legacy JSON `follow` field no longer selects a cached subscription.

The Web graph requests a fixed five-second window every ten seconds while open
(or on Refresh). A smaller new result immediately replaces the old graph; the
12-second grace period for keeping larger old graphs is removed. Read failures
hide the previous drawing, and closing cancels scheduled refreshes and drops
the viewer's diagnostic data. Missing readings can still name peers referenced
by this collection, but they are not counted as reporting Devices.

Validation: 67 focused graph/Monitor/gossip EUnit tests passed; the local Monitor
integration passed with a peer abruptly killed after appearing in the graph:
its report and Monitor row were absent from the very next collection, and no
retained report subscription was created. Web JavaScript syntax checks passed.
No performance measurements, full regression, visual review or live deployment
performed. Rebuild/restart the collector runtime and Web assets; rebuilding
older participating Devices also stops their old unsolicited report traffic.

## Azure maximum Devices per VM — 2026-12-07

Added `--max-per-vm N` to the lab controller (forwarded by OpenSound's
`azure-lab.py` / `bazure` alias). Placement assigns bounded batches, fills
existing VM capacity first and creates additional VMs for the remainder.
Memory admission can still produce fewer than the cap. Omitting the flag
retains memory-only placement; the cap is per invocation, not saved policy.
The flag accepts positive integers with `--devices` and rejects `--one-per-vm`.

Count reductions and zero use recorded Device assignments, independent of the
cap. New VM assignments are tagged immediately so a later deployment failure
does not leave an earlier VM untracked until the final refresh. Over-cap
existing assignments are rejected before placement changes (after considering
the requested count reduction). No automatic cross-VM state/identity migration
is implemented; the error explains this limitation instead of recreating keys.
README/help and the placement preview describe the cap and empty-VM deletion.

Validation: 13 placement tests passed, including explicit cap versus memory,
growth, unchanged count, shrink/zero without the original cap, over-cap refusal
without changes, count reduction under a lower cap and invalid cap values.
CLI help was inspected. No Azure deployment, scale change or live preview run.

## Working-neighbour recovery — 2026-12-07

Fixed the gap between accepted relationships and usable control transport.
When a connected ICE path starts checking/gathering again, `ba_direct_path`
removes its send route and notifies the Session that the working neighbour is
down. `ba_neighbours` frees the slot, publishes the changed view and searches
for replacements using the existing discovery flow. Path-local acceptance is
retained during reconnection; a successful path restores the neighbour without
another admission exchange, subject to the existing incoming capacity limit.
Restoring an old path cannot exceed that limit if replacements filled it.

One reference-tagged 12-second setup/selection timer now covers both unaccepted
paths and accepted reconnecting paths. Successful acceptance/connection cancels
it, stale timeout messages are ignored, and repeated setup on the same pending
attempt does not extend its deadline. Closing a stuck path uses the existing
failure/repair flow. The installed ExICE implementation already checks connected
paths every five seconds and times out silent candidate pairs after eight
seconds; no second heartbeat or Session-wide pulse added. These are nominal
timeouts, subject to process scheduling under load.

This changes live-neighbour accounting, not saved identity, encounter history,
privileges or cached graph-report expiry. Those remain distinct. The default
runtime compiled and 16 focused neighbour/direct-path unit tests passed.
The focused local `session-neighbours-integration.py` check passed: mutual
discovery and return, recovery after transport-worker loss, network-triggered
ICE renewal on both roles, and removal after an abrupt peer kill with no Leave
message. It verifies retained identity/history and unchanged local privileges.
No full regression, iPhone/Azure deployment or live Session modification was
performed. Rebuild/restart each runtime that should use the fix.

## Azure playback investigation — 2026-12-07

Read-only inspection of PCS through the running OpenSound CLI endpoint, Azure
VM inventory, existing lab SSH and selected Devices' web APIs. The fresh list
and five-second graph returned six Devices (three Azure); the UI's 55 entries
are last-reported state, not evidence that all 55 currently answer requests.
Azure confirms all 50 lab Devices run on `ba-dev-1`, a 2-vCPU/8-GB host.

Host readings: load averages 130.31/131.14/120.84, 144–164 runnable threads in
vmstat, 0% CPU idle, no swapping or I/O wait, about 2.6 GB available memory.
A separate two-second sample found 168 runnable threads; most measured CPU
ticks were in the VMs' Erlang scheduler threads, followed by native audio
threads. This establishes severe CPU contention, not which Erlang functions
or scheduler spinning account for it. Placement (`lab-host` and
`lab_placement.py`) gates on memory, not CPU, and therefore admitted all 50.

Device 1 and 20 journals show repeated `engine_setup_timeout`, failed control
paths and `Publication ... lapsed: not kept, no answer`. Direct web snapshot
requests to both timed out. Devices 29, 41 and 49 answered directly; they see
the Mac publication and have approved/running speakers and active subscriptions.
Device 29's snapshot counts 61 setup timeouts and 926 stale media signals.
Fresh graph readings from responding Azure listeners show millions of missing
audio frames. The failure is not explained by absent speaker consent in these
samples. Delayed setup/publication control under host contention is the leading
explanation; other transport/forwarding defects are not excluded.

Evidence: `/private/tmp/azure-audio-{devices,graph,vms}.json`,
`/private/tmp/azure-audio-host-{status,load}.txt`,
`/private/tmp/azure-audio-thread-sample.json`, `/private/tmp/azure-41-inspect.json`
and `/private/tmp/azure-audio-http/`. Linux logs were read through journalctl;
the signed runtime-log download returned unavailable. No runtime, Session,
consent, VM size or placement changes, deployments or test runs performed.
Next compare a smaller active population on the same host, then set capacity
from CPU as well as memory; that comparison has not been run.

## Network-change reasons in runtime logs — 2026-12-07

iOS and macOS now attach `NWPathMonitor` diagnostics to `network_changed`:
changed field names, previous/current status, unsatisfied reason, interface
types used (Wi-Fi, cellular, Ethernet, loopback, other), available interface
names/types, expensive/constrained flags, IPv4/IPv6/DNS support and a bounded
Apple path description. A path change with no differing visible properties
gets an explicit label. BEAM logs these details once before the existing
reconnect actions; callers without details log an unspecified source.

The shared Swift helper formats both Apple hosts' diagnostics. No change to
which notifications trigger reconnection, and no claim that a path update
proves weak Wi-Fi or Wi-Fi Assist. Existing phone logs cannot gain these fields
retroactively; installing the rebuilt app/runtime and observing another update
is still required. iOS README documents the log and installation requirement.

Validation: OpenSoundKit Swift build and BEAM `rebar3 compile` passed; both
Apple host files passed Swift syntax parsing. No full app build, installation,
on-device log verification or regression suite performed.

## CLI graph collection duration — 2026-12-07

`beamaudio monitor --output graph --wait 5` now requests a fixed five-second
collection and returns the available graph successfully, even when incomplete.
It also waits the full duration if every named neighbour answers early. Plain
collection defaults to 10 seconds, with a 120-second maximum. `--until` retains
its existing conditional retries and 120-second default. The API carries the
duration as `t_max_ms`; existing Quiescence deadlines implement the wait, with
no report-count completion limit. Both local request layers allow the longer
call duration. Remote Devices need no protocol change.

Fixed the timeout parser's handling of bare seconds (`5`); absent optional
regex captures previously caused rejection. README and CLI help describe the
new behavior. Focused graph/parser checks passed: 16 tests, zero failures.
The initial two-module test run exposed the bare-seconds bug and also timed out
in the existing process-tree kill test; that unrelated test was excluded from
the focused rerun. No full regression or live Session recollection performed.
The default runtime was compiled; existing running Monitors must restart to
load the changed collection handler. No app build or deployment included.

## Live iPhone neighbour investigation — 2026-12-07

Inspected the owner's PCS Session through an audio-disabled CLI observer,
two explicit `monitor --output graph` collections, remote Inspect and the
iPhone runtime log. No app/runtime implementation or Session settings changed.
Raw evidence is in `/private/tmp/opensound-iphone-{monitor,graph,graph-later,inspect}.json`
and `/private/tmp/opensound-iphone-runtime.log` on the investigating Mac.

- The iPhone (0C15DC65, iPhone 12 mini) initially reported three accepted
  neighbours. The first explicit graph reported four, including the newly
  joined diagnostic observer; one edge had no usable route. The next graph
  reported two, Mac 0608ECAE and the observer. Thus the apparent recovery to
  four was partly caused by inspection, and it did not persist.
- The iPhone log records 79 direct-path resets from 00:02:40 to 00:23:57
  Helsinki time today, paired with Reception reconnects. Numerous path failures
  and media setup timeouts accompany this history. Current iOS source sends
  `network_changed` whenever a subsequent satisfied NWPath compares unequal;
  the log does not include path properties, so actual network changes versus
  unnecessarily broad change detection remain unproven.
- Earlier fresh iPhone audio readings had zero late packets/missing frames;
  the later collection had 16 late, 3,158 missing frames and two jumps.
  These counters do not establish physical speaker output or prove a cause.
- Mac 0608ECAE reported 12 neighbours and Web Mac DC5B9AA9 seven. This matches
  `ba_neighbours:available/2`: four is an outgoing search target, while incoming
  requests may grow the accepted set to three times that target. There is no
  latency-based neighbour selection or routine eviction back to four.
- Reconnecting accepted paths keep their neighbour slot; the 12-second pending
  expiry only closes non-neighbours. Investigate stuck reconnections before
  deciding on an expiry policy. Do not equate admission with usable transport.
- Graph collections were incomplete: eight reports/15 missing, then six/15
  missing. Missing reports alone cannot distinguish offline Devices, old builds
  and failed gossip paths, or reconstruct the entire Session history.

Recommended next investigation: record the network-path change reason, correlate
it with failed/reconnecting control paths, then repair healthy-neighbour recovery.
Do not introduce a strict four-edge cap or evict slow peers from this evidence;
spare incoming capacity currently lets new Devices join a settled mesh.

## Test failure investigation — 2026-12-07

Inspected all ten failed suites in `builds/test-results/20261206-235421`.
No implementation or test sources changed.

- Three native scenarios (sync, routing, ICE gathering) start multiple standalone
  engines without Session scopes. Each now opens the same named
  `ba_audio_connection_stats` ETS table; the second engine fails during init.
  Standalone publication ownership needs a fix; sharing a protected table
  between independent engine owners would not preserve their snapshots.
- CLI smoke: `new_device/2` launches before calling `timeout/1`, so `0ms`
  creates Device state before rejection. Validate before launch.
- CLI Session integration expects remote Monitor rows to have `state=ok`;
  follow-mode rows explicitly use `reported` now.
- Both EUnit failures reproduced with
  `rebar3 eunit --module=ba_audio_worker_tests,ba_audio_restore_events_tests`
  (8 tests, 2 failures). The worker fixture expects an `audio_view` call,
  now an ETS read. The restore fixture expects an immediate transport failure,
  but receiving now searches for a confirmed upstream before starting media.
- Both Swift failures use an obsolete runtime stub: it emits raw snapshots
  instead of `sessions` events (including saved `ui`) and `session` events.
  The host forwards view events and the frontend waits for initial pushed views.
  The stub's old speaker-command expectation also needs updating to `audio_control`.
- Monitor integration retains the departed third Device's last report and
  times out waiting for two reports. Departure propagation remains unresolved;
  shutdown ordering stops direct paths before the Monitor stream sends its
  departure record, a candidate cause requiring verification.
- Privileges integration reproduced with local test sockets: the apparent
  `KeyError: membership` masks a probe reply with `probe_command_failed`,
  `class=exit`, `reason=noproc`, in its snapshot command after creator restart.
  The underlying Session restoration/scope failure remains unresolved.
- Reconnect integration reads `connection.name` immediately after startup,
  but receives a projection without that key. Restoration is asynchronous;
  distinguish a startup-read race from a missing restored Session before fixing.

Validation limited to source/log inspection, the two focused EUnit modules and
the privilege integration reproducer. No full regression, Swift rerun, native
audio measurement or deployment performed.

## Test Devices through the CLI — 2026-12-06

Toward a regression run entirely through `beamaudio`: `beamaudio devices N`
keeps `device-1`…`device-N` in the Session of the running Monitor (or
`--devicename`), starting the missing ones at once and stopping the highest
first; `0` stops all. `kill device` now ends the VMs with SIGKILL, found by the
random instance on their command line (so also a frozen or starting one), and
clears their records: `kill device --all` is the test teardown.
`monitor --output graph` prints the Session graph once, as JSON (the existing
`session_connection_graph` collect). Each Device's graph report now carries its
clock from the published copy (synchronized, time-server readings, last
error), optional so older Devices' reports still decode. CLI output is UTF-8
(a "…" was printed as `\x{2026}`, invalid JSON). Checked by hand with a local
Reception: 20 Devices joined in 1.9 s; the graph of 9 Devices took 2.3 s, all
reported and synchronized; 4 Devices, one frozen with SIGSTOP, killed in
0.3 s with nothing left.

The Session load regression is now that list of `beamaudio` commands
(owner: the waiting and the conditions belong in the CLI, not in Python).
`monitor --createsession` starts an audio-less Monitor in a new Session;
`devices N`; `monitor --output graph --until joined|settled|playing|silent`
collects until the condition holds or `--wait` passes, printing the checks
with the failing Devices named (`ba_cli_graph`); `control --onair true|false`
puts a Device on air (the Monitor grants `on_air`) and returns once it
streams to a neighbour. Playback starts once every Device is in with a
neighbour; `playing` then also requires the neighbour target of 4 (the search
converged and stopped), one direct-link group and synchronized clocks. The
broadcast is the engine's tone from the test's settings
(`tests/control/session-load.config`); `ba_audio_capture` now reads that
setting through `ba_settings`. `kill device` also kills each VM's process
tree, so the audio engines end with it. Between steps the test prints this
Mac's CPU and memory and its Devices by kind. Removed: the probe-based load
driver, its audio analysis, frame traces, worker-pause checks, per-VM Erlang
statistics and the load-only probe operations (about 2,000 lines of Python
and Erlang). At 16 Devices every step passed: joined 1.6 s, graph joined
2.3 s, on air 0.6 s, playing 2.2 s, off air 0.4 s, silent 2.2 s; nothing left
running. Not yet run at 100 or 1000. The lost diagnostics come back as
`beamaudio` features that tests and engineers share (owner); the order is in
PLAN, "Diagnostics as `beamaudio` features".

## Neighbour search keeps trying — 2026-12-06

In 100-Device runs 1–5 Devices had no neighbour 20 s after joining. One such
Device had tried all 8 contacts from its single Reception lookup, 2 s each;
no direct path came up during the join burst, so it waited out the 20 s
search and 5 s of backoff, then connected at once. The search now follows
the owner's design: a contact gets 1 s, then the next is tried while the
earlier attempt stays open and is still taken if it connects; one Reception
call per search names up to eight contacts, which are tried again in turn,
one a second, until the target of four is reached (the joining load stays
with Devices, not Reception); and a Device left with no neighbour while
others exist searches again at once instead of backing off. Attempts that
never connected are closed when the search ends. At 100 Devices and 20 s,
signed exchanges and UDP reachability went from failing to 100/100, join to
exchange 3.6 s on average and 6.1 s at most (measured with a version that
asked Reception again each second; the one-call version passes the
neighbour, membership, peer admission and gossip tests, not yet rerun at 100). The on-air
audio paths still need longer than 20 s there (31.5 s in a 60 s run). The
neighbour, membership, peer admission and gossip integration tests pass;
session-reconnect fails as it did before this change (no `name` in the
connection).

## Tunnels are not network changes — 2026-12-06

The failing 16-Device run above replaced audio connections in two waves (125
provider connections for about 45 streams; the passing run made 30). The
macOS log shows why: `remotepairingd` (Xcode's link to a paired iPhone)
created and removed tunnel interfaces `utun5`/`utun6`, each with an IPv6
address, four times in 15 s, and about once a minute since 15:41. Every
receiver's 2 s address check saw a new network and restarted ICE; providers
followed. The passing run had no tunnel events. `ba_audio_route` now ignores
point-to-point interfaces (every `utun` on macOS is one; Wi-Fi and Ethernet
are not). Unit test: `tunnels_are_not_part_of_the_network_test`. Not yet
rerun with tunnels coming and going. This narrows the owner's "react to any
network change" (PLAN Next 1) to changes outside tunnels; a VPN switching on
or off no longer restarts connections at once.

## Monitor reports on the river — 2026-12-06

Followed Monitor reports were addressed to each watcher. A relay reaches only
one Device beyond the sender, so in a 16-Device run the 4 Devices three hops
from the publisher never reached its Monitor (the app's live graph uses the
same path). Reports now go on the river (`monitor_report:N` blocks, compressed,
kept by every Device, not saved to disk) and only when a Device's connections
change, at most once a second, while another Device follows. Counters,
measurements, meters and timestamps are not changes; a path that starts
sending is. Meters reach the Monitor through the levels gossip, so the report
carries none. A new Monitor starts from the reports already kept.

16 Devices, 20 s: two runs. Both saw every audio path ready on the Monitor
(7.1 s and 5.1 s). The second passed everything with 4–6 reports per Device
(8,045 block arrivals). The first failed packet re-requests above 1% on 14 of
15 listeners; it sent 10–12 reports per Device (17,812 arrivals) because
providers' native connection rows kept disappearing and restarting their
counters, which turned edges closed and open about once a second. That churn
is not explained yet. Not measured at 100 or 150 Devices.

## Quieter response-time reports — 2026-12-06

A 150-Device regression timed out on air: graph reads slowed from about 1 s to
58 s while the Mac used half its cores. In 110 s, 4,160 `response` reports
reached every Device about 2.3 times each: 1.44M arrivals, 92% of all gossip.
Only the slowest fresh report sets the response time, so
`ba_response_time:report/2` now stays quiet while this Device is more than
25 ms faster than another Device's report from the last 12 s. Unit test:
`a_device_clearly_faster_than_a_recent_report_stays_quiet_test`. The signed
exchange check in `session-load.py` now prints why a Device failed it. Not yet
verified at 100 or 150 Devices. `ba_audio_worker_tests` and
`ba_audio_restore_events_tests` fail before and after this change.

## 75-Device regression timing — 2026-12-06

`./scripts/regress-test 75 15` now passes; 75 30 failed before. Causes, all in
the test harness or collection timing, not the Devices (a sampled failing run
used about one of ten cores):
- Every probe request waited at most 20 s, so a Monitor collection allowed
  ~28 s was abandoned. Requests with `t_max_ms` now wait that much longer.
- The one-shot Monitor graph waited to its deadline even when complete. It now
  ends once every Device named as a neighbour in the reports has reported
  (75/75 in 2.5–3.2 s instead of 22–30 s). A first version that waited for the
  "known members" ended at 6/75: a Device knows only its own neighbours.
- The UDP reachability check discarded a whole round when one Device's read was
  slow, reporting 1/75. Each answer now counts on its own (75/75 within 10 s);
  a failure reports how many Devices did not answer and the slowest answer.
- The tone plays for half the phase limit. At 75 Devices audio paths to every
  listener, standbys included, opened after 7.5–8.0 s, then the Monitor took
  ~3 s, so 10 s is too short for the on-air phase and 15 s passes.
Runs do not share state: each has its own state folder, Reception, identities
and processes.

## Audio counters in graph nodes — 2026-12-06

The regression no longer asks the native engine for status or levels. The
engine's once-per-second push now carries output callbacks and per-speaker and
per-capture counters, read from atomics on the packet thread; graph snapshots
carry them with the Device's published meters as `audio` in each node, and
Monitor reports accept them. The test reads one graph while the tone plays and
asserts audio received, tone rendered and the publisher's sent packets from it;
late packets, missing frames, jumps and capture overruns are reported. The
sampler, its 500 ms request and cadence assertions, `timed_command` and the
engine command trace were removed. `./scripts/regress-test 5 5` passed in
`session-load-audio-yax436n3`. Missing frames now count only from the first
packet a listener received: it enters the stream there, and earlier audio was
never sent to it. Before that change each listener reported the stream's
opening (16,128 frames) as missing. A listener counts as having listened when it
played at least 1 s of consecutive received audio (`longest_run_ms`). Packet
re-requests (NACK) are tried once per open input of the stream: first the
connection the stream arrives on, then 30 ms later each held standby
(`ba_stream_routing` gives the engine every input as `upstreams`). A held
provider or mirror keeps its connection as `standby`: it sends no stream there
but answers re-requests, and resends do not count as sent audio. A listener
with no standby asks once. A resend no longer changes the connection the
stream is taken to come from. Speakers publish
`retry_requests` and `recovered`, captures `retransmits`, and the regression
asserts re-requests stay within 1% of a listener's received packets. A 5/5 run
passed with zero re-requests (`session-load-audio-h5p0elw8`, 4 connected
standbys, none sent audio). `./scripts/regress-test 5 5 LOSS` (`--loss`,
`BA_TEST_LOSS`) makes the publisher drop that percent of first sends and
resends; listeners then must recover packets, and publish `standby_recovered`,
packets recovered over another input than the stream's source. At 2% the active
input answered every first request (159 asked, 159 recovered, no missing
frames), since only first sends were dropped then. At 10% with resends dropped
too (`session-load-audio-3iv8ojkd`) the run passed: 928 asked, 819 recovered,
79 of them from a held standby (16–25 per listener), 12 packets (2,304 frames)
lost for good, every listener heard at least 3.6 s without a gap. Their
frequency under real load is not yet measured. `ba_audio_worker_tests` and
`ba_audio_restore_events_tests` fail on this and the previous commit.

## Speaker startup measurements — 2026-12-06

Each Device now measures speaker readiness itself: the media worker times
from its first `start_speaker` attempt to an open speaker (retries included)
and `ba_audio_receiver` keeps the 16 newest values, published with its state.
Graph snapshots carry them in each node as `audio_measurements`
(`speaker_start_ms`: `at_ms`, `value`), so the Monitor, UI and regression read
the same data. The regression asserts every listener's on-air graph node has a
measurement within the speed limit; it makes no request of its own for it.

## Regression failure investigation — 2026-12-06

In `session-load-audio-y88sxfm4` and `session-load-audio-2mpuol1i`, status
timeouts clustered around 1.7–2.1 s after on-air. Successful native execution
was fast; the traces did not identify which preceding native commands delayed
the failed requests. In `session-load-audio-wvzz5hkk`, one standby was still
connecting in the on-air snapshot; its receiver closed normally and a new
receiver opened about two seconds later. The reason for that change is not
established. Added passive tracing of engine command names, IDs and replies,
and report nearby commands for timeouts and later receiver changes for a missing
standby; this issues no additional native requests. A 5/7 verification stopped
on a signed exchange before the trace phase. A 5/15 run passed in
`session-load-audio-820d7kl_` and recorded command/reply events; it did not
reproduce either failure. Nine focused tests passed.

## Published graph readings — 2026-12-06

Graph snapshots now read published membership, meter and cached native
connection counters rather than synchronously querying the Session or native
engine. The native engine now publishes connection snapshots once per second;
the Device stores them as a published copy. Counters are unavailable until a
snapshot arrives or when it is stale. The native packet thread collects the
snapshot, so its effect under load remains to be measured. A rebuilt native
engine is needed on each platform.

`./scripts/regress-test 50 7` passed in `session-load-audio-ifcxyeu7`: all 49
listeners received and rendered audio, the on-air and off-air graphs passed,
and teardown passed. The focused graph EUnit suite also passed 11 tests. This
is partial: the regression still directly samples native status and levels,
and its one-shot Session collection is not yet the Monitor/UI follow path.

## Native status diagnostics — 2026-12-06

Regression sampling is staggered, and completed diagnostic requests record
Erlang queue, native round-trip and native execution times. The 500 ms limit is
unchanged. The report compares intervals spanning failed status requests with
late, missing-frame and jump counter changes; it cannot establish causation.
Timeouts have no completed breakdown. A lighter native snapshot remains a
measurement-driven follow-up rather than an assumed fix.
Erlang compilation and nine focused Python tests passed. The native engine has
not been rebuilt and the instrumented regression has not yet been run; native
execution timings require a rebuilt engine.

## Operation timing reference — 2026-12-06

Added [operation timing](OPERATION_TIMING.md) covering discovery, Reception,
reads, graph collection, audio setup and teardown, and regression deadlines.
It distinguishes recorded reasons from values whose rationale is not recorded.
No runtime timings changed. Early graph completion needs an explicit expected
Device ID set and complete block validation; implementation remains planned.

## Regression wrapper defaults — 2026-12-06

`./scripts/regress-test` now defaults to 16 Devices and a five-second time
limit. The owner observed that 30/5 works and 50/5 fails and is investigating.
The new defaults have not been run.

## Fail-fast session regression — 2026-12-06

The regression stops between phases after a failed join, signed exchange, UDP
reachability, chat, clock, quiet graph, on-air graph or off-air teardown/graph
check. It reports affected Devices within the failed phase and retains the
existing cleanup of processes and temporary state; recorded artifacts remain.
The color and fail-fast changes have not been run or tested yet.

## Timed regression audio window — 2026-12-06

The test tone is the native capture source started by on-air. The load test
collects on-air Device and Monitor graphs within the user-specified time
limit, plays for that duration, then shares the same limit between off-air
confirmation and checking that all published media workers and connections
are gone. It collects the off-air graphs within the same limit and
asserts that no stream edges remain. These checks do not independently
enumerate native resources. The on-air graph is sampled repeatedly until each
listener has an active sending path, giving standby paths time to appear while
reserving part of the deadline for the Monitor. The wrapper also applies the
supplied limit to join, peer exchange, routes and chat.

Eight focused tests passed. `./scripts/regress-test 5 5` passed in
`session-load-audio-peqkvl5j`: four listeners received and rendered the tone,
the graph recorded four active and four standby streams, all five Monitor
reports arrived, and off-air teardown and graphs passed. An earlier run passed
the active-path graph but sampled before standby paths opened; the graph retry
was adjusted before the passing run. No larger run was performed.

## Audio levels in connection graphs — 2026-12-06

Graph nodes now group the Device name, locally observed connection status and
available levels in a compact card. Devices without a local status reading say
so; a last-message timestamp is not presented as an active connection. The
cards stay the same size during zoom and remain to be checked visually.
The eight graph layout and viewport tests and a status-formatting check passed.

Connection graphs include available published levels keyed by Device ID. The
UI displays peak dB for air, microphone and output, marking reports older than
five seconds with `~`. Missing readings remain unknown; graph reports retain
the existing inspection permission and update-on-change behavior. Local graphs
use already available local and gossip readings without requesting more gossip.
Visual verification on the target apps remains for the owner.
The focused graph suite passed 11 tests; compilation and a UI level-formatting
check passed. No device regression or visual test was run for this change.

## Monitor graph collection at 128 Devices — 2026-12-06

In `session-load-audio-tud6zq3p`, graph blocks continued to arrive after the
collector had ended on a two-second idle gap, and 327 signed blocks were flooded
through the Session. One-shot graph reports are now compressed before being
split into gossip blocks; the decoder still accepts uncompressed reports and
limits decompressed output to 128 KiB. Graph collections use their existing
maximum deadline rather than stopping on an idle gap. This affects one-shot
full graph reads, which may now take the full configured collection time; the
continuous Monitor and UI follow path is unchanged. Older Devices cannot decode
compressed one-shot reports, so rebuild all peers before using full collection.

63 focused graph, Monitor and gossip EUnit tests passed, including compressed
and legacy round trips and an oversized decompression rejection. The requested
128-Device/30-second regression (`session-load-audio-kfkp31__`) still failed.
It assembled 102/128 on-air reports in 10.62 s, versus 7/128 previously. All
127 remote Devices sent 131 blocks, of which 105 were observed and 26 missed
during the collection; the previous run sent 327 and observed 38. Quiet graph
coverage was 128/128 in 10.03 s. All 127 listeners requested, received and
rendered tone, but stream/graph assertions and native responsiveness checks
failed (53/1368 status reads failed, 10/1368 level reads failed, with 6 slow
successful reads for each; maximum sample gap 4225.2 ms). The comparison is one
run each and does not establish a causal effect on audio. Further investigation
is needed for missing blocks, trace/host load and the remaining audio failures.

## Playback gossip comparison — 2026-12-06

Listeners still measure locally on the existing Trickle schedule. They send
the first two response batches for automatic-response warmup, then send when
the mean moves by at least 25 ms from the last transmitted mean or after six
seconds without a report (the next sample can be up to roughly three seconds
later). Freshness is 12 seconds to accommodate that cadence. Local observations
remain current, and stopping playback clears the sent baseline. Level-interest
requests are delayed by a random 0–250 ms; a recently received peer request
suppresses a pending local announcement. Local and remote meter publishing is
coalesced for 250 ms. This keeps the existing wire format and inspect policy.
38 focused EUnit tests passed, including changes, stable measurements, refresh
and coalescing. Automatic adjustment tests pass; real network reaction time
under load has not been measured separately.

The requested 128-Device, 30-second regression (`session-load-audio-tud6zq3p`)
failed: control and quiet graph passed, 126/127 listeners received and rendered
audio, and the on-air Monitor assembled only 7/128 reports. It observed 38/327
graph blocks; 289 were missing during collection. Native status reads failed
42/1423 and levels 23/1423, plus five and two successful reads respectively
exceeded 500 ms; maximum sampling gap was 4383 ms. Nine streams were deleted.

Compared with `session-load-audio-5tswg5md` (same 128/30 command), level-interest
records fell from 125 to 33 and their arrivals including duplicates from 66,476
to 17,632. Response records rose from 834 to 953 while the number of reporting
listeners rose from 93 to 126; in the last ten seconds reports per reporting
listener fell from 3.23 to 2.63. Most consecutive transmitted means differed
by at least 25 ms, so the change did not eliminate response traffic under this
unstable workload. Audio improved from 93/127 to 126/127, while Monitor reports
fell from 72/128 to 7/128; this single-run comparison does not establish cause.
These counts include tracing overhead and are not byte or network-capacity
measurements. Product apps and remote Devices were not rebuilt or deployed.

## Load-test measurements — 2026-12-06

The Session regression now records elapsed monotonic time and outcome for each
native status and levels read; it prints counts, p95 and maximum and asserts
success within the existing 500 ms timeout. It also checks each Device has at
least two samples and no sampling gap over 3 seconds. On-air Monitor diagnostics
count distinct graph-response authors and blocks signed and observed by the
requester during collection; missing authors and blocks fail the test, alongside
the existing accepted-report coverage and deadline assertions. The counts are
saved in `summary.json`, including individual native readings and sample gaps.
They measure the instrumented run, not unloaded engine or network latency.

In `session-load-audio-5tswg5md`, control and quiet graph checks passed for
128 Devices. The on-air Monitor assembled 72/128 reports; all 127 other
Devices sent 336 graph blocks, 196 were observed and 140 were not observed
during the collection. Native status reads succeeded 1459/1524 times (p95
443.616 ms, max 1014.192 ms); levels succeeded 1488/1524 times (p95 236.148 ms,
max 856.866 ms). Audio reached and rendered tone on 93/127 listeners; the run
failed. The sampling-gap and successful-read-over-500-ms checks were added
while that run was already executing, so checked afterward from its raw trace:
59 Devices exceeded the 3-second sampling gap (maximum 3561.844 ms), and three
successful status reads and one level read exceeded 500 ms. The new checks
have not yet been exercised in a second full run. Two targeted Python tests,
Erlang trace compilation and Python syntax checks passed.

## 128-Device load investigation — 2026-12-06

In the subsequent 128-Device run (`session-load-audio-3w9nvxye`), all 127
listeners received audio, 124 measured tone, and the direct graph connected all
Devices. Six stream workers closed (down from 294); no description timeout was
recorded, while one route-update timeout and one native remote-command timeout
remained. The three listeners without a measured tone opened speakers at
27.2–28.6 seconds and reported fresh audio at 27.6–29.9 seconds, near the
30-second cutoff. That timing may explain a missed sample, but does not prove
that the tone would have been measured later.

For the on-air Monitor request all 127 remote Devices signed graph blocks:
334 blocks in total. The requester saw blocks from 70 authors, but could
reassemble only 55 remote reports plus its own within the collection window.
These are session-wide gossip records, which every neighbour forwards; trace
input also included 456,131 received `response` records during the audio
window. These counts include duplicate arrivals, not unique gossip messages.
The run's trace files totalled 536 MB (64 Devices: 142 MB), and 195 native
status and 176 level samples timed out across the 128-Device run. The test
recorded 15 samples per Device instead of 29 at 64 Devices. This shows
substantial diagnostic and system load, but the available trace does not
identify whether the engine, OS audio, scheduling, gossip or tracing caused
the slow reads or missing blocks. Do not treat a longer deadline as a fix.

The owner's 30-second `session-load-audio-x70lsqh4` run joined all 128 and
delivered audio to all 127 listeners at least once, but failed audio graph and
stream assertions. The trace recorded 294 in-window stream deletions, including
19 providers timing out on synchronous source descriptions and six on route
updates; many others ended normally or with their owner. Some engine status
samples also timed out. These observations do not identify the original cause
of every closure. Monitor collected 124/128 on-air reports by its deadline.

Providers now request their source description asynchronously, coalescing
candidate updates while waiting and using the latest description when the
reply arrives. This removes the one-second blocking call and its associated
provider exit; setup and source lifecycle still govern unavailable sources.
19 focused media and receiver EUnit tests passed, including a deliberately
unresponsive source. Route updates and some source/native calls still block;
this change has not been validated by another load run.

The sampled playback counters included late packets on 113 listeners and
missing frames on all 127, including startup; cumulative counts do not isolate
the audible period. The publisher's last capture sample reported zero overruns
and zero capture jumps. This supports investigating playback timing and host
load, without proving which caused the crackling. No physical speaker timing
or packet-by-packet delivery guarantee is established by these counters.

## 16-Device regression and ICE signalling — 2026-12-06

Incremental ICE descriptions were incorrectly marked complete by the compact
stream signalling format. Subsequent candidates were rejected by libjuice and
the provider treated the error as an ICE restart. This explains the connection
replacement mechanism seen in the failed 16-Device graph. The compact format
now carries an explicit incomplete marker; descriptions without it remain
complete. Candidate deduplication ignores renumbered foundations, since the
compact format sorts and renumbers candidates. Older builds reject the new
incomplete marker: rebuild all participating Devices together.

The regression now prints pass/fail counts for join, exchanges, chat, clocks,
UDP reachability, graph phases and individual listener audio assertions, plus
all per-Device failure reasons. It retains the full JSON counters and report.
With the same 30-second audio window, the 16-Device run passed: 15/15 listener
requests, promises, open speakers, audio and rendered tone; both graph checks
and all control assertions passed. It recorded 30 open streams, 15 standbys,
four forwarding Devices, two stream deletions and no duplicate observations.
Artifacts: `builds/test-artifacts/session-load-audio-mfrmbvk0/`. Focused EUnit
tests (18) and the native ICE gathering test passed. The native engine was
rebuilt; product apps and remote Devices were not rebuilt or deployed. This
run does not prove zero packet loss or deadline compliance.

## Regression command — 2026-12-06

`scripts/regress-test` compiles the control runtime and local Reception before
running the Session load test. It defaults to 200 Devices and 90 seconds of
audio; positional arguments select another count and duration. Shell syntax was
checked; the regression itself was not run. The native engine must be built first.
It now ends with an explicit PASS or FAIL, including preparation errors, while
preserving the exit status.

The owner's later 16-Device run (`session-load-audio-_qf7cx5d`) passed join,
signed exchange, chat, clock and 16/16 Monitor report collection, but failed
audio and both on-air graph assertions. The publisher generated capture frames
but sent zero audio packets. Four direct listeners obtained promises and opened
speakers; no packets arrived, so they could not become forwarding providers and
the other 11 had no confirmed provider to request. The final graph shows all
four provider endpoints replacing connections (current path `none`, old
connection retained); the trace does not establish why. No fix is verified.

## Regression 100: ICE setup and published graph reads — 2026-12-06

The saved failure trace showed providers with a connected host route waiting
for STUN gathering to finish before advertising their stream endpoint. Native
ICE now emits descriptions as candidates arrive and at gathering completion.
Repeated descriptions add only new candidates to the existing agent; changed
credentials still replace the connection. Providers preserve their current
connection while answering candidate updates. No regression deadlines, duration
or assertions were relaxed. The native engine was rebuilt for these checks.

The focused native `tests/macOS/ice-gathering.escript` passed: two engines
connected in 503 ms while a deliberately silent STUN socket was still pending.
It also checks repeated descriptions, a later candidate and completion without
audio hardware. The standard 100-Device, 30-second audio rerun under
`builds/test-artifacts/session-load-audio-n5o8nb1q/` delivered and rendered tone
on all 99 listeners, with 396 stream creations, no start failures or in-window
deletions, 198 open stream connections and 49 forwarding Devices. All 100
Devices passed join, signed exchange and clock checks; all 99 received Chat.

That run still failed its Monitor graph assertion: all 100 reports arrived,
but busy media workers on two Devices missed seven endpoint reads. The direct graph was
complete. Workers now send their bounded connection metadata to their owner
on initialization and topology changes; the owner publishes it through
`ba_published_state`, including alternate receiver paths, and removes stopped
workers. Graph reads use that copy instead of waiting 250 ms on each worker.
Notifications follow publication. Native packet counters remain an explicit
bounded engine query. Compilation and 26 focused media, receiver and graph
EUnit tests passed, including reading metadata from an unresponsive worker,
updates and ignoring late updates from an untracked worker.

The final standard rerun (`session-load-audio-4_nrxr_g`) again passed control
checks and collected 100/100 graph reports in 3.27 s quiet and 3.76 s on air,
but audio failed: the first eight receivers could not open output. Two native
stack samples both locate the stall in `MacShell::start_output`, inside
`AudioObjectGetPropertyData` / `HALSystem::InitializeDevices` waiting on Core
Audio IPC; packet and ICE threads remained live. The eight orphaned test
engines were removed after capturing stacks alongside that run's artifacts.
No live app was stopped and the host audio service was not restarted.
Consequently, a passing full regression after the graph fix is still pending.

Packet-quality limit: existing assertions prove some received audio and a
rendered tone, not exact packet completeness or every-packet deadlines. In the
99-listener audio run, late-window sample deltas covered roughly 8.15–9.17 s
per Device and counted 202,199 accepted packets, with no increases in late,
early, rejected, missing-frame, unmapped or duplicate counters. Startup did
record missing frames and packets before clock mapping. These readings must
not be presented as zero loss across the entire 30-second startup window.

## Fixed-size graph styling during zoom — 2026-12-06

Graph zoom now transforms node coordinates into screen space before drawing.
Line thickness, dashes, arrowheads, parallel-line gaps, node circles and label
text/backgrounds keep their CSS-pixel size. Labels follow nodes when panned,
including offscreen, rather than clamping to the viewport edge. This changes
rendering only, without layout or network work. Frontend syntax and whitespace
checks passed; the apps have not been rebuilt or visually tested for this change.

## Regression 100 audio failure — 2026-12-06

Ran the standard `tests/control/session-load.py --devices 100` scenario, using
normal interface discovery/ICE, a disposable local Reception and time server,
and the full 30-second audio window. Erlang compiled before the run. All 100
Devices joined, completed signed round trips and synchronized their clocks;
all 99 chat recipients received the message, within 15 ms at the last recipient.
Both quiet and on-air Monitor graphs collected 100/100 reports, in 3.37 and
8.95 seconds respectively.

The audio phase failed. Only 82 listeners issued a signed listen request, 69
obtained a delivery promise, 53 received audio and 50 measured rendered tone.
Both on-air graphs lacked a complete open audio path from the publisher.
The trace recorded 272 stream creations, no start failures, 28 deletions and
no duplicate arrivals. Its final graph had 251 neighbour links, 106 open stream
connections and 39 connected standbys. Neighbour counts ranged from 1–10 in
the quiet snapshot and 4–11 in the final snapshot. The 17 listeners without a
signed listen request nevertheless recorded incoming publication gossip.
These observations locate incomplete setup but do not establish its cause.

The run exited with failure and cleaned up its disposable runtimes. Full traces,
graphs and per-Device failures are under
`builds/test-artifacts/session-load-audio-burn7y4i/`, including `summary.json`.
No runtime code, assertions or timing limits were changed for this run.

## Graph zoom and pan — 2026-12-06

The shared graph supports mouse/touch dragging, two-finger pinch and mouse-wheel
or trackpad zoom anchored to the gesture position. Plus/minus buttons zoom around
the canvas centre; Fit restores the whole graph. With the canvas focused, arrows
pan, plus/minus zoom and zero resets. Graph gestures do not trigger app page zoom.
The view persists across graph refreshes and resets when reopened. Gestures only
redraw cached positions, coalesced per animation frame, without layout or network
work. Pointer capture is released when gestures cancel or the dialog closes.

All eight focused graph checks passed, covering placement, gesture anchors,
pinch-to-pan transitions, wheel/WebKit gestures, keyboard controls and reset.
Syntax and whitespace checks passed. Native apps have not been rebuilt and
iPhone gesture behavior remains for manual testing.

## Mesh layout for the UI graph — 2026-12-06

Replaced the self-centred radial drawing with Fruchterman–Reingold force-directed
placement. Connected nodes attract and nodes repel, producing shorter links with
space between devices. The local Device has its existing visual marker but no
special position. Parallel gossip/audio lines retain their colours and offsets;
duplicate connections do not multiply the layout's attraction.

Layouts are cached by Session tab and topology. Status/counter refreshes reuse
positions; changes start from existing positions. The solver yields inside its
pair loop and advances in approximately two-millisecond scheduled slices. It
stops after settling iterations and is cancelled when the dialog closes. Resizes
start from scaled positions. This is a layout heuristic, not a proof of globally
minimum total line length.

All four focused layout tests passed, including shorter clustered links, node
spacing, a non-local hub, cache reuse, parallel streams and a yielding 100-node
layout. Frontend syntax checks passed. Native apps have not been rebuilt and
on-device appearance, performance and audio impact remain for manual testing.

## Quiet monitoring and presence — 2026-12-06

Removed the startup `here=true` announcement and local "is online" chat notices.
Orderly departure is a transient neighbour signal and removes that relationship;
old online announcements are accepted without action. Departure is not restored
from disk on rejoin.

Continuous Monitor reads announce one subscription, then consume published
reports. Updated Devices send public capabilities, connection graphs and allowed
active meters directly to the subscriber when projected state changes. Timestamp,
packet-counter and capability-revision changes alone do not send reports.
Media workers notify topology changes; a separate monitored job assembles reports.
The expanded UI graph shares the same subscription and local copies. One-shot
collections and regression diagnostic snapshots retain their fresh-read behavior.
Recent addressed contact through Reception no longer creates a graph edge unless
the peer is still an accepted neighbour.

Local reads renew a local 15-second lease, without gossip renewal. Expiry sends
one unsubscribe. Orderly Session shutdown withdraws reports and subscriptions.
Subscriptions are not persisted. Cached graphs are labelled last reported and
meters age locally. Abrupt crashes still need later observations to establish
failure; cached reports are not proof of current liveness. Older Devices need
rebuilding to supply streaming reports.

The Monitor rate is the total-count difference divided by actual time between
refreshes, avoiding the quiet-end sampling of the old collection loop. Its first
frame retains the trailing-second count.

The 72 focused unit checks passed. After the departure/graph fix, all 33 affected
Monitor/map checks passed again. The three-Device loopback check measured zero
new gossip during repeated idle Monitor and expanded-graph refreshes, complete
initial reports, and pushed arrival/departure updates. Unit checks also cover
block reassembly, stale updates, unsubscription, signed packet size and rate
calculation. Erlang compiled and frontend syntax checks passed. No iPhone/Azure
deployment or 16/100-device regression is included in this change.

## Neighbours in the Device UI — 2026-12-06

Session status publishes the accepted neighbour IDs from its membership state.
The shared UI uses that list for live rows and their count, excluding temporary
ICE paths and previously connected Devices. An accepted neighbour stays listed
during connection repair until membership removes it. Discovery target and
inbound capacity are unchanged. Network-change restarts remain unresolved.

All 32 frontend state tests passed, including candidates, connected probes, old
connections, connection repair, removal and Session switching. Erlang compiled
and frontend syntax checks passed. Native apps have not been rebuilt or tested
on-device for this change.

## Response-time control feedback — 2026-12-05

The requested response-time choice blinks while the last confirmed choice
stays selected. The app command returns an acknowledgement without a Session
snapshot. The published offset policy settles the control, and refusal or
timeout appears beside it. Updates reach the control even while it has focus.
The browser regression held the reply, switched panels, then published the
new setting. The iPhone timing report still needs an on-device check.

## Event-driven app views and Device work — 2026-12-05

Apps receive initial Session views and chat through the existing event stream.
Published changes replace snapshot polling, including cached settings,
capabilities, membership, and chat. Gossip status updates at its age boundaries.
In the shared frontend, audio controls and other affected parts update
independently, and hidden panels render when opened.

Reception sends queue from a published route view. Gossip persistence and
Device settings disk writes run outside their packet or settings handlers.
Session creation and replacement hand lifecycle operations to monitored
workers. Audio control work is serialized per control, with asynchronous
speaker startup and separate mute confirmation. On iPhone the app requests
microphone permission before sending the command to the native engine.

Permission revocation still waits for a verified stop in the configuration
owner. Some media startup and routing calls remain synchronous in their
workers. The source change has no on-device iPhone hang trace.

Regression 16 reproduced a broadcast stall. A supervised Session worker
tried to read Device-wide consent from its Session scope. The configuration
now reads the shared published table explicitly. The focused consent and
audio control tests passed, including a read from a supervised Session worker.
The macOS loopback rerun passed the full 30-second audio phase. All 15
listeners rendered the tone, five mirrors sent audio, and no duplicates
were observed. The Monitor collected all 16 graph reports both before and
during the broadcast.

## Neighbour discovery with addressed callbacks — 2026-12-05

A Device takes a fresh Reception sample and uses one search ID across its
contacts. Each contact can introduce it to several peers through at most
three gossip hops and a 250 ms forwarding window. A responder addresses its
ICE offer to the signed author over an existing direct path or the Session
mailbox. Gossip relays keep only enough state to deduplicate the search.
Old builds can still accept a seed connection, and forwarding the new
search and handling its callbacks require the updated build.

The focused loopback integration passed mutual acceptance, fresh discovery
after restart, and keeping previously connected Devices visible after
disconnection. The Sweden and iPhone paths have not been retested with
this change.

## Sweden lab Session reconnection — 2026-12-05

The Sweden lab and the two Macs had matching invitations and reported the
same Reception endpoint, but a fresh Mac-side lookup returned only the
local Devices. Restarting Sweden Device 5 restored direct paths to both Macs.
A rolling restart of the remaining nine Devices restored the full graph.
Both sides reported the same 12 Devices, and native send counters increased
on streams to all ten Sweden listeners. The iPhone was absent at the final
check. The restart restored discovery without a code or Reception deployment
change. Why the Sweden registrations stopped appearing remains unverified.

When the partition recurred, fresh lookups from both networks returned the
three local Devices and none of the Sweden Devices. Render logged repeated
Reception restarts. The client now refreshes its mailbox registrations every
30 seconds, using a presence reply to check that Reception responds. A
missing reply, lost authentication or closed WebSocket reconnects the client.
When Reception returns, Devices below their neighbour target take a fresh
sample while retaining their existing paths.

The earlier implementation passed the focused tests and a local Reception
restart check. Sweden Device 5 also reached both Macs and the iPhone with
that build. The final source revision and full lab rollout remain unverified.

## 100-Device load follow-up

The Mac hardware name is cached per VM. Gossip reuses signature verification
for byte-identical copies of retained river records and still checks their
current validity. Stream discovery starts its 500 ms interval when gossip
finishes processing the previous request. Going off air confirms native
capture stop before revoking broadcast consent, and capture withdraws its
publication asynchronously.

The 100-Device Mac loopback run passed. Monitor collected 100/100 reports
while quiet (3.32 s) and on air (9.74 s). All 99 listeners rendered the tone.
The final graph had 238 neighbour links, 99 sending streams and 99 held
standbys. No duplicate audio was reported. The shortest signing gap was
499.335 ms within the scheduler's millisecond tolerance, even with one seek
waiting 1.97 s in gossip's mailbox. The trace now times seek dispatch and
signing without tracing every inbound datagram handler's return state.

## Published membership and bounded network requests

Device snapshots use published join, membership and ICE path state.
The view stream follows changes, including join and leave in progress.
Peer read retries share one deadline, and graph collection bounds its wait
and samples media workers concurrently. Signed gossip uses its existing
wire format and ordering.

The 16-Device loopback rerun passed with join, membership and ICE workers
deliberately paused during a Device snapshot. Monitor returned all 16
reports before and during playback, and all 15 listeners rendered the
tone. The first run failed during the on-air follow-up and the rerun did
not reproduce it. In the passing run, the maximum time from seek submission
to gossip dispatch was 0.131 ms. Maximum handler wall times were 0.325 ms
for seek and 19.486 ms for an incoming UDP datagram. The measurements
cover the 16-Device loopback case.

## Audio command acceptance and completion

ON AIR, microphone and speaker controls use the `audio_control` Device
command. Its immediate reply carries a request ID and pending state. The
published audio control state tracks completion, failure and supersession,
while the UI continues to display confirmed audio state. The legacy CLI
commands retain their reply format.

Regression 16 accepted ON AIR, returned status and sent chat with the
audio worker suspended. It confirmed ON AIR and off-air after release. All
15 listeners rendered the tone and both graphs had complete coverage.

## Published audio state

Ordinary Device snapshots and command replies read protected, Session-scoped
copies of audio state. The view stream subscribes to changes. Meter
refreshes share one pending request and retain the last reading on timeout.
Detailed transport diagnostics use their own bounded request.

The 16-Device loopback regression passed with complete graphs before and
during playback. All 15 listeners rendered the tone. Focused tests also
covered reads while a publisher was busy, unchanged notifications, late
meter replies, and a transport diagnostic waiting while ordinary reads
still succeeded.

## Session graph regression

The 16- and 100-Device audio regressions check each local Erlang graph and
require complete Monitor graphs before and during playback. The 16-Device
loopback run received all reports in 2.40 s quiet and 2.47 s on air. Both
graph checks passed with 39 neighbour links, and the on-air graph had 15
active and 15 held streams. All 15 listeners rendered the tone. The overall
regression failed because one Device's gossip signed two seek requests
487.766 ms apart. The focused graph and Monitor unit tests passed.

## Session Device activity — 2026-12-05

The Devices page shows a colored bullet beside each live Session Device's
connection status. The runtime classifies the latest valid peer message
or signed gossip from the Device using the 10- and 60-second thresholds.
The current Session outline is thinner and extends farther at both ends.
The focused gossip and web state tests passed. Visual inspection is pending.

## Monitor messages and graph totals — 2026-12-05

The terminal Monitor reserves four lines after a blank separator for the
latest new signed gossip the Inspector received. Above them it shows the
running count of new records, the count received in the preceding second,
and the count of rejected incoming messages. It collects bounded graph reports across
the Session, shows response coverage, connection counts and path ranges,
and includes both graphs in its JSON snapshot. The OpenSound modal refreshes
its graph every three seconds, including known neighbours whose links
are down, with separate lines for gossip and audio. **Show all Devices**
uses the Monitor's Session-wide topology collection alongside a presence
request. Devices that report presence without readings still appear in the
graph. The live cluster was left untouched.

## ICE route classification off the gossip path — 2026-12-05

The direct-path worker caches the selected ICE route in ETS and refreshes it
outside the datagram handlers. Gossip reads that cache. A reply from a
superseded connection cannot repopulate the cache. All 39 focused direct-path
and gossip unit tests passed.

The 100-Device loopback rerun passed the control phase and verified all 198
media connections, including 99 held standbys. Discovery still submitted
requests at least 499.1 ms apart. Gossip signed requests faster than the
499 ms threshold on 19 Devices. The shortest gap was 12.9 ms, where the first
request waited 503.4 ms before signing. All 99 listeners opened speakers and
accepted packets. The native output meter measured the tone on 82 listeners.
Both pacing and playback checks failed the regression.

## 100-Device audio regression — 2026-12-05

The 16- and 100-Device presets now run the same 30-second audio scenario.
The Erlang probe writes the graph artifact directly, and buffered trace files
handle the larger gossip volume. The 100-Device Mac loopback runs passed the
control checks and all 99 listeners rendered audio with zero reported duplicates.
One completed run verified all 198 media connections, including 99 standbys.

The full regression still fails at this size. In the last run the shortest
discovery submission gap was 499.2 ms, while gossip signed some queued
requests 19.6 ms apart. One Device's native connection read also failed,
leaving several endpoints unverified in the final graph. The Erlang probe
wrote the 300,354-byte graph successfully.

## Shared connection graphs — 2026-12-05

`ba_connection_map` reads local connection metadata and assembles neighbour
and directed media graphs from Device snapshots. The owner-local Device API
returns the local view, including one-sided edges. Regression 16 requests the
merged graphs from Erlang before teardown and uses them for assertions and
the JSON and Mermaid artifacts. The loopback run passed with 41 neighbour
links and 30 live media connections, including 15 held standbys. All three
focused graph assembly tests passed.

## Two upstream providers and response-time reporting — 2026-12-04

Each listener opens one sending path and keeps at most one more path connected
on hold. Removing the active path or losing its audio resumes the standby.
Playback announcements update Device status and leave existing report timers
and Automatic analysis alone. Each listening Device starts its report timer
on its first playback and contributes one aggregate batch per interval.

Regression 16 passed on macOS loopback. All 15 listeners rendered the tone
with one sending path and one held standby each. The native counters recorded
109,286 audio sends on active paths, none on standbys, and no duplicate
arrivals. Over 30 seconds the run recorded 15 playback announcements,
181 measurement batches, and one Automatic setting change from 1,500 to
400 ms at 5.44 seconds. Thirty-eight focused EUnit tests passed, including
standby activation on simulated loss and reporting timer continuity.
Hardware playback interruption during failover remains unmeasured.

## Mirroring through live neighbours — 2026-12-04

The freshness check now runs on its first heartbeat, including on VMs
whose monotonic clock starts negative. Listeners pace discovery at 500 ms
per neighbour and wait for confirmation from the publisher as well as mirrors
so a listener opens its endpoint after the provider's contract is ready.
The native engine combines forwarding routes from all receiver workers that
share a stream. Each worker changes its own routes independently.

The 30-second macOS loopback regression passed. All 15 listeners sent signed
requests, received a matching delivery promise, and rendered the tone.
Ten relied on mirrors. The pre-shutdown snapshot measured 37 UDP neighbour
links and 69 open media connections, with successful native sends on every
connection. It recorded 49,152 duplicate arrivals (21 observations dropped),
97 holds, 54 resumes and no stream deletions during the window. Fifteen
focused EUnit tests passed. Azure and iPhone rejoin were outside this run.

## Distributed audio in regression 16 — 2026-12-04

The local 16-Device regression records a timed native tone broadcast, gossip
record metadata, media attempts, hold/resume and native duplicate observations.
The first 20-second loopback run passed join, signed exchange, chat and clock
checks. All 15 listeners saw the publication. Only the publisher's four
direct neighbours opened speakers and rendered the tone. The trace recorded
four `listen:` sends, 457 `seek:` sends and 451 capacity replies with zero
confirmed feeds. Eight media workers started, with no deletions, holds,
resumes or reported duplicate packets during the window.

`ba_media_session:check_fresh/1` defaults its last-check timestamp to zero.
This VM's monotonic clock starts negative, so the first freshness poll never
runs. Playback was measured on one Mac; forwarding across hosts remains
unverified.

## Neighbour feed discovery and freshness gating — 2026-12-04

Added addressed `seek:` and `feed:` control records (`ba_stream_format`,
`ba_gossip_record`, `ba_gossip_events`), fresh-packet tracking in
`ba_media_session` (`audio_fresh`), and neighbour search/confirmation in
`ba_audio_receiver`. Listeners share pending searches per publication, forward
each search ID at most once with bounded fan-out (4) and depth (4), and open
paths only to neighbours that confirm they are the source or are receiving fresh
audio. Waiting neighbours without fresh audio reply only with `capacity`,
preventing them from reporting a usable feed to each other when the source is
unreachable. Focused EUnit tests (`ba_audio_receiver_tests`,
`ba_audio_feed_tests`, `ba_media_session_tests`, `ba_gossip_tests`: 52 tests)
passed. End-to-end Session-level diamond audio and NACK recovery through a
forwarder remain unverified on live Devices.

## Waiting stream requests — 2026-12-04

An authorized stream endpoint is retained while its source is unavailable,
retried locally, and removed on withdrawal or contract removal. Audio
automation prepares forwarding contracts for contacts while speaker consent is
active. Focused Erlang tests cover waiting and withdrawal. Ordinary listeners
still contact their original source, so neighbour discovery, multiple
upstreams and end-to-end forwarding are not implemented yet.

## Shared receiver and route registration — 2026-12-04

Connected media workers register their neighbour connections by SSRC. Workers
with matching keys and rates share a native receiver until the last worker
stops. Focused Erlang tests cover automatic hold and resume, while a macOS
four-engine test covers the shared receiver and real duplicate observations.
The test configures its routes and applies flow decisions directly. Addressed
observations report duplicates or renewed need for audio. Providers currently
respond by pausing or resuming their own output. Ordinary
subscriptions still start only one upstream worker, and the full Session-level
diamond remains untested.

## Forwarding control — 2026-12-04

An active receiver can accept a stream request from an explicitly contracted
listener. The ordinary listener does not yet initiate requests to forwarders.
Its media worker tracks at most 16 downstream workers, applies their individual
hold and resume states, and supplies a fresh authenticated packet index and
position for a late join. Focused Erlang tests cover the route updates. The
normal listener still opens only one upstream worker for a subscription, so
the automatic multipath registration and Session-level diamond remain open.

## Native forwarding experiment — 2026-12-04

Explicitly configured native routes forward authenticated original audio and
sender reports, relay clock probes to the source, and keep packet history for
downstream NACKs. A macOS four-engine diamond test passed with real ICE, a
100 ms source-clock offset, duplicate detection and manually applied hold and
resume decisions. The SRTP test checks report authentication and replay. The
test does not exercise NACK recovery through a forwarder. Erlang subscription
setup, per-neighbour flow control and a sending budget remain incomplete.

## Erlang stream routing and neighbours — 2026-12-04

`src/network/stream_routing/` owns route selection, standby probes and
addressed stream control. `src/network/neighbours/` owns discovery, presence
and direct-path recovery. The existing audio receiver and Session processes
still own their respective state.

Erlang compiled and 45 focused routing, direct-path and gossip tests passed.
The local neighbour integration check passed, including rediscovery after
losing every neighbour. The integration check covers control, without audio.

## Native receive and playback separation — 2026-12-04

`receiver.cpp` owns SRTP, duplicate observations, loss recovery and sender
timing reports. `playback.cpp` accepts authenticated FLAC frames and time
mappings for local decoding, buffering, scheduling and resampling. The
engine still attaches one playback instance to each receiver and keeps
the same Erlang commands and status fields.

The macOS build, native SRTP test, two-path routing test and four-second
playback timing measurement passed. The worst mean scheduling error in
that run was 21.2 µs. Physical playback alignment was not measured.

## Audio route selection and standby control — 2026-12-04

The routing modules live in `src/network/stream_routing/`. Erlang compares
confirmed copies of the same stream and keeps a timely input active before
holding redundant feeds. A standby can resume without closing its ICE
connection. Signed flow commands are scoped to a Device's current attempt.

The focused Erlang checks passed, including 32 inputs, mixed first arrivals,
standby probes and recovery, and delivery of addressed flow commands. The
native duplicate check also passed. On macOS, the routing integration check
passed with a real sender and receiver and two local ICE connections. Real
duplicate packets produced a hold decision, the remaining route kept carrying
packets, and the held route resumed on the same connection. Routing through
distinct neighbours still needs forwarding and input registration from step 3.

## Duplicate observations from the native engine — 2026-12-04

The engine delivers bounded SRTP replay observation batches to Erlang, with
the arriving connection and timing metadata. A byte-for-byte match in the
short native history also identifies the first authenticated copy. The packet
thread never waits for the reporter, and the batches include a dropped count.
The [stream guide](SESSION_STREAMS.md) documents the Erlang reader.

The focused SRTP test covered repeats on the same connection, copies from a
second connection and unseen old packets. A local fixture passed one
observation from the native packet path through the real port to Erlang.
Live Devices and high fan-out traffic have not been tested; route decisions
are the next step.

## Neighbour audio forwarding experiment — 2026-12-04

The local SRTP test confirmed that the native library reports different
results for a repeat within the replay window and an unseen packet older
than that window. The arrival connection is separate metadata from ICE.
The [implementation plan](PLAN.md#audio-forwarding-through-neighbours) starts
with duplicate observations in Erlang, followed by hold/resume, native
forwarding and neighbour subscription. Live stream behaviour is unchanged.

## Azure lab status — 2026-12-04

`--status` reads each multi-Device VM's status through Azure Run Command
using the current Azure CLI login. It does not use a local SSH key or update
the SSH firewall rule. Empty groups are reported without failing the check.
A local check through the OpenSound wrapper covered an empty group, a status
larger than the Run Command output limit before compression, and a failed
remote command. Validation on an Azure VM is pending.

## Device list collection and volume — 2026-12-03

The Monitor collects up to 20 replies from other Devices per Session.
The terminal Device list has no row cap and collects for up to 120 seconds
with a five-second quiet window. The signed deadline and CLI socket support
the longer request. Mic, speaker and broadcast peaks are shown when Devices
share them. Older peaks are marked with a tilde. A synthetic 10,000-Device
reply passed the local socket check. Live 10,000-Device coverage remains
unmeasured.


## Session restart and test follow-up — 2026-12-03

Startup now distinguishes a missing Session connection checkpoint from
one explicitly cleared by Leave or Ban. A configured tab with no checkpoint
can still bootstrap from its saved invitation. The CLI smoke test waits for
peer discovery and the gossiped Session name after readiness. The idle
receiver fixture uses the current activity message, and the Chromium fixture
finds macOS Chrome by default. The two Session restart checks, CLI smoke
test and Chromium fixture passed.

## Five-second playback and compact Monitor — 2026-12-03

The native receive ring now holds about 5.25 seconds, with a 5-second
Response time limit. Two local Mac receivers showed zero early or late
drops and no new missing frames after warm-up at 5 seconds. The longer
warm-up run recorded 102.3 µs worst mean scheduling error against a
100 µs test limit. Physical and network playback remain to be checked.

The app offers Automatic, 350 ms and 5 s. Switching back to Automatic
starts at 1,500 ms and keeps a 400 ms floor. Monitor channel cells omit
their header labels. The delay column uses the per-Device measurements
from the Response time process and marks older readings with a tilde.


## Packaged Mac build and owner checks — 2026-12-03

The owner confirmed page zoom and a fresh join after deployment, and
closed stale Web Device records as an issue. The packaged Mac app passed
strict code-signature verification. Its bundled ERTS 17.1.1 matches the
installed Homebrew OTP 29.1.2 binary byte for byte. The audio engine links
`ei` statically from that installation. The app advertises macOS 14.2,
but the bundled BEAM executable and the `libei` archive target macOS 27.0.

## One-shot Device list and Monitor — 2026-12-03

`list` prints one copy of the Session and Device tables that
`monitor` refreshes. Both commands accept the old `--all` flag. The commands share collection and rendering
for terminal output. The list JSON keeps its responder array. Help
describes both modes. Compilation and the CLI Session smoke test passed.

## Adaptive Automatic Response time — 2026-12-03

New Sessions start at 1,500 ms. The designated grant holder uses the
slowest fresh listener average with a logarithmic margin. Rises get an
immediate adjustment and a five-second analysis. Decreases need ten
seconds of sustained lower estimates. Each listener continues to report
its own batches. Core compilation, focused Erlang tests and WebApp
state tests passed. Physical playback and late packet rates await
verification on real Devices.

## Device names, privilege marks and speaker status — 2026-12-03

Signed discovery replies fill in remembered labels for Devices already
connected in that Session. A Device view uses the remembered label when
a current neighbour label is unavailable. The Monitor and Device UI use
the same grant, on-air and ban symbols beside names. The Monitor shows
ready speakers and running audio in red, keeping their state labels.
Neighbour recovery keeps its pending search after a partial inbound
connection. Focused Erlang and frontend tests, the browser fixture and
loopback peer admission passed.

## Monitor Device header and privileges — 2026-12-03

The monitor displays its local Device once above the Session tables. Device
names carry compact markers for their Session privileges. The focused CLI
integration test verified the header position, privilege markers, and saved
JSON with two open Sessions on loopback.

## Device-owned Session activity — 2026-12-03

The Device includes `session.activity` in its snapshot. A broadcast takes
priority. Otherwise a connected neighbour means Quiet and no connected
neighbours means Empty. The app and monitor display that field. Core and web
unit tests passed. The local CLI integration checked a Quiet Session and an
Empty Session through the monitor's saved JSON.

## Monitor Session activity — 2026-12-03

The monitor shows green Quiet or red On air above the aligned Device table.
It uses current broadcast reports or unpaused broadcast offers known to the
monitor. Core compilation, ten monitor unit tests, and terminal checks at
48 and 105 columns passed. The layout check used synthetic Device rows.

## Compact monitor rows and live audio color — 2026-12-03

The monitor shows one aligned line per Device with no blank lines between rows.
Live microphone, speaker and broadcast states use red, matching the app.
The ten monitor unit tests passed. A terminal output check kept sixteen Device
rows aligned within 48, 80 and 105 columns.

## Monitor links and Device identity layout — 2026-12-03

The monitor shows two lines per Device, with aligned status, ID and controls
under the name. Blank lines separate Devices and a single rule introduces
the list. The private snapshot has a local file link. The app also shows the
instance ID beside the status. Ten monitor unit tests, terminal output checks
at 48 and 107 columns, and WebApp syntax checks passed. The file click and
updated app layout have not been checked by hand.

## Monitor Sessions and VS Code test task — 2026-12-03

- The monitor shows each open Session and writes the latest frame to the
  Device's private `monitor-snapshot.json`. `--details` shows Device IDs and
  the latest available playback delay reports. Core compilation and the
  two-Session CLI check passed. The fixture used no playback hardware.
  The full test run exposed six unit assertions for the previous layout and
  escape codes in captured monitor output. Updated the assertions and limited
  terminal escapes to actual terminal output. All ten monitor unit tests and
  the focused CLI Session-memory check passed.
- The workspace's **Run Tests 16** task selects the automatic suites plus the
  16-Device load regression. The runner's unit checks and the test selection
  passed. The selected suites were not run as part of setting up the shortcut.

## Terminal monitor Device rows — 2026-12-03

The monitor shows the name and status, then mic, speaker and on-air state.
Names shorten to fit the terminal. Only channel errors and recorded failures
add lines. JSON still carries the full diagnostics. Core compilation and
a focused render check at 48, 80 and 120 columns passed.

## Narrow Device rows — 2026-12-03

The shared OpenSound row reserves one line each for the name and status.
Both truncate to fit. Removing the initial badge frees space, and widths up
to 420 px omit the unavailable remote microphone and speaker controls.
JavaScript syntax and diff checks passed. Visual confirmation is pending.

## Monitor discovery and Session rename — 2026-12-03

- Monitor requests public capability snapshots through Quiescence gossip.
  Previously known Devices stay visible when a reply times out. Session meter
  gossip still honors the publisher's Inspect setting. Detailed remote
  diagnostics use explicit Inspect.
- Admins (`grant` holders) rename the Session. Updated Devices ignore legacy
  rename wishes. Devices learn the newest signed `session_name` record as
  neighbours exchange their retained river records.
- Core compilation, the loopback CLI integration and the WebApp state tests
  passed. The loopback check covers an admin rename learned by a fresh join,
  an on-air-only Device denied a rename, and public monitor replies.
- The six live Azure VMs answered the Device API on ports 8766–8771. Their
  frontend returned HTTP 404. Port 80 timed out and the live lab web firewall
  rule still allowed 8766–8999. The OpenSound redeploy wrapper uploads the built
  frontend and the core update sets the service and firewall to port 80.

## CLI Quiescence requests — 2026-12-03

- `beamaudio` starts a detached, audio-disabled CLI Device; `list --all` asks
  for responding Session Devices. The die-off limit and maximum can be supplied
  in milliseconds. Signed request and response records carry their UTC deadline
  and stop being accepted or forwarded after it, subject to clock accuracy.
- Compiled and checked expiry boundaries plus isolated CLI Session integration.
  The protocol needs updated builds on requesters, responders and intermediate
  gossip Devices; it has not been deployed or verified in the live Session.

## Inspector session-wide Device request — 2026-12-03

- Added a signed gossip request and bounded reply collector, defaulting to a two-second idle timeout without a new author and a ten-second
  deadline. It returns responding
  Device IDs and public names; silence is not proof of absence. Join's existing
  eight-second search and contact pacing are unchanged.
- `beamaudio get devices --devicename NAME` uses the selected Session Device.
  The core compiled and the isolated three-Device loopback CLI integration
  passed. It has not been deployed or checked against the live Session; older
  Devices cannot forward or answer the new gossip topics.

## Windows startup, Internet ICE and 5 s Response time — 2026-12-03

- Fixed Windows web startup's missing Elixir environment, packaging's old
  DeviceWeb build path and the retired ba_core cleanup hook (Windows reports
  `x86_64-pc-windows`, not `win32`). The old ba_core output had shadowed the
  current CLI and hidden its `web` command. The Windows build now ends with an
  explicit success message; the native backend and CLI web service start.
- Start Web UI.cmd now runs `beamaudio web`, then monitors the same OpenSound
  Device. It copies master settings while retaining the CLI identity. Native
  Windows Credential Manager identities and state paths are unchanged.
- ICE gathering on this Windows host produced eight host candidates before
  the ninth, public STUN candidate; the old first-eight truncation dropped it.
  Bounded selection now keeps NAT/relay candidates and routable host addresses
  ahead of extra IPv6 link-local interfaces, preserving the 8/640-byte limits.
- Windows and Azure-1 exchanged a synthetic chat message in both directions.
  The owner confirmed hearing their home Mac's music on Windows in the school's
  Wi-Fi network. Native counters showed an active NAT path and zero relay
  paths; audio did not traverse TURN or Reception. Physical synchronization
  between speakers was not tested.
- Response choices are Automatic, 250 ms and 5 s, with the shared policy,
  preview validation and native engine accepting up to 5000 ms. Focused ICE
  and Response time EUnit: 18 passed; frontend state tests: 29 passed. Existing
  Azure VMs retain their published Linux release until the next normal update.
- The owner authorized UDP from every peer IP in Azure; the live NSG and
  network template now allow it. Default Internet outbound remains allowed;
  SSH remains separate. Local OpenSound .env now holds the lab account settings.
- iPhone joins locally but sees no peers: its connectivity failure is not
  diagnosed without iPhone-side evidence; the shared ICE fix is not yet deployed
  to the iPhone. The working Windows playback was left uninterrupted.

## device.config and the CLI defaults test — 2026-12-03

- The Device's settings file is now `device.config` (was `settings.config`), the
  master is `src/device/configuration/device.config`, and builds copy it to
  `builds/CLI/` and `builds/webapp/` under that name. A Device that has the old
  `settings.config` and no `device.config` has it renamed at start
  (`old_file_name_is_migrated_test`). Older entries below use the old name.
- `tests/control/cli-defaults-integration.py` starts a real CLI Device from the
  master (copied to `builds/CLI` as the build does) and checks that it took the
  saved Session and automation. Checked: it passes, and fails with a broken
  master. The other CLI integration tests set `BA_DEFAULT_SETTINGS=''` so they
  start from the built-in defaults; `ba_cli_device` keeps a launcher's choice.

## Master settings for every Device — 2026-12-03

- `src/device/configuration/settings.config` is the owner's plain-text master,
  written in the form a Device writes its own file (automation, consent,
  mic_live, muted, open_sessions, saved_sessions with the Session's link, ui),
  taken from the real OpenSound Device's file. Builds copy it (`builds/CLI/`,
  `builds/webapp/`; the launchers pass it as `BA_DEFAULT_SETTINGS`) and
  `azure-lab.py` always copies it to each lab VM
  (`/etc/ba-device-master.config`). `ba_settings` reads it as defaults for
  what a Device has not set, and never writes it into the Device's file. A lab
  Device joins the Session saved in it on its first start (`bin/lab-device`);
  no separate invitation setting exists. The file holds a real invitation and
  is in a public repository: the owner's decision. Unit test
  `master_defaults_test`.

## Web app on the lab Devices — 2026-12-03

- The lab release carries `src/webapp` and its dependencies (`web/`), and
  `bin/lab-device` starts them when `BA_WEB_PORT` is set (8765 + VM number,
  open to anyone, owner's decision: the web service has an `open` option that
  listens on every address and accepts any Host, still requiring Origin = Host;
  the lab firewall allows 8766-8999 from anywhere). `azure-lab.py --devices`
  copies the front end to each VM (`--web-assets`; the OpenSound wrapper builds
  and passes `builds/WebApp`) and prints each Device's address (`--list`
  lists them). VM host keys come from the setup output through Azure. Checked locally: a lab Device with
  `BA_WEB_PORT` serves the front end, `/api/session` and a `snapshot` command.
  Not run on Azure yet.

## Web app moved to src/webapp — 2026-12-03

- Owner's layout: source in `src/webapp` (was `apps/device_web`), build output
  in `builds/webapp` (was `builds/intermediates/DeviceWeb`). Module and
  application names (`ba_device_web*`) are unchanged. The core's `rebar.config`
  now lists its source folders, so it does not compile `src/webapp`.

## Given Device names — 2026-12-03

- Owner's request after the first Azure run: the five lab Devices showed as
  "Linux 17A924C7", because the app hides a label's second part (a host name).
- `BA_DEVICE_GIVEN_NAME` gives a Device a name to show. `ba_device_label`
  writes it in “quotes” in place of the hardware name ("Linux | “Azure-1” |
  17A924C7"); `|` in it becomes `/`. `BA_DEVICE_NAME` stays the hardware name
  (the Mac app's computer name, the iPhone model). No wire change: the signed
  Device record still carries one name, and older apps show it as before.
- Web app: `nameParts` returns `given`; a Device row reads **Azure-1** Linux
  17A924C7, and other names `Azure-1 · Linux · 17A924C7`.
- Lab: `device-init.sh` sets both variables, so a release from before this
  change still passes the connection check, which ignores the quotes. The
  release workflow's boot test checks the quoted name.

## Azure lab: new Devices from a Linux release — 2026-12-02

- `.github/workflows/lab-device.yml` builds the Linux x86-64 Device release
  (`tests/lab/azure/release.sh`: relx with ERTS, about 40 MB) on Ubuntu 24.04,
  boots it once and publishes it as the rolling `lab-device` prerelease. Not
  yet run on GitHub: it starts with the next push to `main`.
- `azure-lab.py --devices N` replaces earlier Device VMs with N new ones
  (`ba-dev-1` …, Devices Azure-1 …). Each downloads the release, checks its
  SHA-256, makes a new identity and joins the `.env` invitation
  (`tests/lab/azure/device-init.sh`, `bin/lab-device`). `--tear` empties the
  lab resource group after confirmation. Settings come from `.env`.
- Connection check: `bin/lab-device` writes `lab-status.json` every 2 s, and
  each VM's setup script waits until its Device is admitted, has a direct
  path and has heard from every other Azure-N, so the deployment succeeds
  only then. `--devices` refuses to run beside other VMs in the group, whose
  Devices could carry the same names.
- Retired the two-host build-and-test mode (`lab.py`, `azure/main.bicep`,
  `azure/setup.sh`); `azure-lab.py` now needs `--devices N` or `--tear`.
- The subscription's policy denies scale sets and allows only some D-series
  sizes, so these are separate `Standard_D1_v2` VMs (1 vCPU).
- Checked: the release boots non-distributed through `bin/lab-device` (87 MB).
  Locally (Mac build), two lab Devices joined a Session and the connection
  check passed for both, and failed as it should when a third was expected.
  Azure what-if previews pass for `--devices 2` and `--tear`. No Device VM has
  been created yet.

## Forget, Ban and the Devices list — 2026-12-02

- Owner's decision (PLAN "Forget, Ban and the Devices list"): Kick and Kick
  everyone are removed, with `ba_session:revoke/1`, `ba_join:kick_everyone/0`,
  the `remove_device` and `kick_everyone` commands and the `kick` and
  `kick_everyone` records. The `kick_everyone` privilege is now `ban`; a
  Device's own saved `kick_everyone` loads as `ban`.
- Forget (`ba_session:forget/1`, command `forget_device`) is local and
  always allowed: it closes the direct path and drops the Device from this
  run's memory.
- Ban (`ba_session:ban/2`, command `ban_device`) makes a `ban` gossip record
  about the Device's permanent ID; `banned: false` unbans. `ba_gossip` keeps
  the banned set and refuses records by banned authors. Every Device forgets
  a banned Device, and its audio, playback and chat code treat it as
  excluded (`ba_device_state:blocked/1`). The banned Device leaves, gives up
  its privileges and clears its return intent. Snapshots list `banned` and
  leave banned Devices out of `devices` and `connected_this_run`.
- The OpenSound Devices list no longer shows this Device. Each row menu has
  Forget and Ban, and a list of banned Devices offers Unban.
- `ba_session_records` fixed a same-millisecond race: an older gossip record
  with an equal revision no longer hides this Device's newer setting.
- `session-kick-integration.py` is now `session-ban-integration.py`.
- Passed: 192 core and 7 Device Web EUnit tests, the full automatic run
  (27 passed; Windows-only tests unavailable here) and the 100-Device load
  test. `session-peer-admission` fails about one run in three before and after
  this change (a restarted Device is slow to meet the others). Web tests: 40
  unit tests under Node 26 and the browser test with local Chrome. The runner's
  Node 22 is broken on this Mac (`libsimdjson`). OpenSoundKit's six tests
  pass with the air-buttons test's stub fix (another Device on air).

## The application is the Device — 2026-12-02

- Owner's decision: starting the runtime always starts a Device, so the OTP
  application `ba_core` is now `ba_device`, and its root supervisor `ba_sup`
  is now `ba_device_sup`. The per-Session Device Handler and its supervisors
  are `ba_session_device_handler`, `ba_session_device_sup` and
  `ba_session_device_worker_sup`. Each Session's root supervisor now registers
  in its scope as `ba_session_sup`.
- Application environment keys and the release name moved with the
  application (`-ba_device Key Value`; `rel/ba_device`; iOS bundles
  `lib/ba_device-0.1.0`). Identity storage and wire constants are unchanged.

## Shared Device startup — 2026-12-02

- `beamaudio:start/0` starts the same Device runtime for the app hosts, CLI
  and integration probes. The Device loads its own settings and restores
  saved participation. Explicit CLI consent and Session commands apply after
  that startup. A CLI monitor uses normal Device restoration before it
  uses an invitation for an idle observer.
- `beamaudio:start_clean/1` gives tests a new identity and directory with no
  saved Session. A startup test verified persistent settings and Session
  return, and verified that a clean start leaves the existing state intact.
- Passed 190 core and seven Device Web EUnit tests. Local CLI
  Session memory and neighbour startup integration tests passed. Native app
  packages were not rebuilt for this change.

## Persistent Azure Devices in the live Session — 2026-12-02

- Azure-1 and Azure-2 are running as named CLI Devices with persistent local
  state. Their saved and live Session IDs match the Mac's saved Session.
  The Azure Devices have a direct link to each other. The Mac appears in
  neither Device's current paths nor its connection history for this run.
- The deployed lab firewall allows new inbound UDP only from the lab subnet.
  Both processes bind locally to their private lab addresses. This limits
  Internet reachability. Their runtime logs were empty, so the exact failure
  point of any attempted connection to the Mac remains unverified.

## School network investigation — 2026-12-02

- The iPhone runtime log records 11 failed gossip path attempts to three peer
  IDs between 15:52:44 and 15:53:47 Helsinki time. Two IDs were later identified
  as Azure-1 and Azure-2. The third remains unidentified. The iPhone log does
  not record which local or remote ICE candidates were exchanged or tested.
- Separate bursts of UDP `enotconn` warnings at 15:42:31 and 15:58:57 onward
  included crashes and supervised restarts of ExICE's mDNS resolver. This
  confirms a socket error in those windows. The cause of the failed links,
  the school's UDP policy and the need for TURN remain unverified.

## Two-host Azure lab — 2026-12-02

- The OpenSound `azure-lab.py` command now previews, deploys, prepares and
  tests two Ubuntu 24.04 hosts. JSON config removes the PyYAML dependency.
  The education subscription permits Standard_D2_v5, but rejected the earlier
  B-series size. Both hosts built with OTP 29.1.2 and Elixir 1.20.5.
- Two distinct disposable Devices joined one Session on separate Azure VMs;
  connected direct UDP routes and chat delivery passed in both directions.
  SSH uses verified host keys and is restricted to the controller's public /32;
  direct UDP uses 10.77.1.10 and 10.77.1.11 with public STUN disabled.
- The original private plaintext Reception URL was rejected by the runtime,
  which permits plaintext only on loopback. The lab now explicitly uses the
  application's existing shared TLS Reception, with synthetic identities and
  test messages. No custom certificates, containers, VPN or Bastion are needed.
- This verifies Session signalling and direct chat, not native audio, speaker
  timing, Internet/NAT behavior or continued delivery after Reception loss.
  The VMs, disks and public IPs remain provisioned and billable.

## Windows check-up: network watch, tests, 16-Device load — 2026-12-02

- Windows now reports network path changes like the Mac and iPhone hosts:
  `ba_network_watch.exe` (`src/bridge/platforms/Windows/network_watch.c`,
  `NotifyIpInterfaceChange` and unicast address notifications, coalesced for
  500 ms) prints a line when the usable path (up adapters with a gateway,
  their addresses and gateways) changes; the OpenSound Windows host sends
  `network_changed`. Built and started; a real network switch is not yet
  owner-tested.
- Engine clock mapping (owner, 2026-12-02: simplify): no 5 s timer. The
  engine maps its clock once per `ba_clock` reading (every five minutes and
  after a resume or network change), from the fastest of five port probes,
  and takes up the difference evenly until the next reading.
  `audio-engine-sync` then passed twice on Windows, clock probe included.
- Session load harness: probe stdin is an ordinary pipe written from a
  thread (asyncio's overlapped stdin pipe never delivered a line to erl on
  Windows), and probes run two dirty I/O schedulers (on Windows the waiting
  stdin read holds one; with only one, direct paths never connected).
- Tests updated to the current code: privileges waits for the gossiped
  decline; the Windows rejoin test removes per-Session checkpoints
  (`sessions/*/`); the Windows web test follows `create_session`'s new ID;
  `ba_media_session_tests` gives the provider its peer; the capability test
  expects playback control only on macOS. `audio-engine-sync` has a Windows
  scheduling mark of 500 µs (IAudioClock is coarser). `run-tests.py` reads
  physical memory on Windows.
- Open (Windows): `audio-engine-sync`'s clock probe still fails about one run
  in three. Three engines on one host disagree by 0.1 to 0.9 ms (the test
  allows the probe round trip plus 50 µs): each engine's mapping to the
  Erlang clock goes through the port, and Windows port timing varies.
  `session-neighbours` (temporary folder still in use at cleanup) and
  `session-peer-admission` (third Device not seen in time) each failed once
  after passing; timing flakes, not investigated further.
- Verified on Windows 11 (15 GB): all automatic tests applicable here pass;
  `session-load.py --devices 16` passed twice (16/16 exchange, routes and
  chat). `ba_clock_tests:system_reference_test` failed once in four runs
  (system clock more than 50 ms from the reading; Windows time service).
  Reception release smoke needs a built release and was not run.

## Private Session lab prototype — 2026-12-02

- A [single lab config and Azure template](../tests/lab/README.md) describe
  the private subnet, VMs and Device counts. A controller reuses the Session
  probe over stdio (SSH on real hosts) to check direct routes and chat.
- Bicep compiled locally. Loopback passed with two and four distinct
  Devices; both publishers reached every other Device. The original
  two-Device load regression still passed. No Azure preview, deployment,
  cross-host UDP, post-Reception outage or native audio has been verified.

## Large clock corrections re-position once — 2026-12-02

- Live baseline before this change: on the congested Wi-Fi only 3 of 256
  probes were trusted and they put the Mac's clock 86 ms behind the iPhone's,
  but the applied correction was −0.7 ms. The first estimate came from four
  slow probes, and later corrections could move only 1 ms/s (about 85 s).
- A speaker now applies a trusted estimate more than 20 ms (the engine's
  re-position threshold) from its correction at once when four probes in a
  row agree; smaller differences still slew. `transport.timing.applied_steps`
  counts these re-positions. Engine sync test (skews 0, +300, −150 ms), clock
  filter test and disconnect test pass, with no steps on loopback. No
  automated test makes the first probes slow, so the step path is first
  exercised on the Devices.

## Clock estimate trusts only the fastest probes — 2026-12-01

- On the congested Mac Wi-Fi (fastest round trip 12–19 ms, median about
  460 ms) the previous estimate, the median of the fastest quarter of the last
  8 s, wandered by ±20 ms. `ProbeStats` now keeps only probes within the
  fastest round trip plus max(1 ms, half of it) over the last minute and fits
  offset and rate across them when at least eight span 5 s; otherwise it
  takes their median. The applied correction and the reported figures use
  the same estimate. Drift is reported only when it was fitted;
  `transport.timing.trusted` counts the probes used.
- `tests/transport/clock-filter.py` (macOS, registered in the runner) feeds
  simulated links. True offset 37 ms plus 20 ppm drift; 6 ms each way, with
  busy probes queueing about 300 ms up and 100 ms down: error 0.02 ms with 10%
  fast probes (previous estimate 5.0 ms), 0.8 ms with 2% (previous 9.0 ms),
  0.002 ms on a clean link; drift 20.3 ppm where fitted. The engine sync test
  passes with clock skews of 0, +300 and −150 ms. Not yet run between the Mac
  and the iPhone.

## UTC read every five minutes; load tests check it — 2026-12-01

- `ba_clock` asks its time server at start, then every five minutes instead
  of every minute (owner), and now also after a network change: the host's
  `network_changed` command re-reads the clock in every Session. Before, only
  a resume did, although SESSION_TIME.md said both. `status/0` counts the
  readings from the server (`ntp_readings`).
- `tests/control/local_sntp.py` is a loopback SNTP server for tests. The
  Session load test points every Device at it (`BA_TEST_SNTP_PORT` in the
  probe) and fails unless each Device in the Session has at least one server
  reading and no clock error before teardown. 16 Devices: 16 synced, 64
  replies. 100 Devices: 100 synced, 400 replies; every other load check
  passed. 1000 Devices was not run (this host has 24 GB; it needs about
  70 GB). Unit tests unchanged; the neighbour, reconnect, membership and CLI
  API integration tests pass. The network-change re-read is not covered by a
  test and was not exercised on a device.

## Listeners place streams on their own clock — 2026-12-01

- Each speaker applies its clock measurement: the sender's report times are
  moved onto this Device's clock by the measured offset before they place
  the stream. The estimate is the median of the lowest-round-trip quarter of
  the last 32 probes; the first applies at once, later ones move at most
  0.25 ms per probe. `transport.timing.applied_offset_us` shows it.
  Playback and the measured need no longer include either Device's UTC error.
- `audio-engine-sync.escript --skew-ms N` sets receiver 2's clock N ms off.
  With +300 and −150 ms (Response time 200 ms) it measured and applied the
  skew within 0.5 ms; after one early re-position there was no late,
  rejected or re-positioned audio, and both receivers measured the same
  27 ms need. Silent runs now play at −80 dB so the need is measured. Not
  yet run between the Mac and the iPhone; there is still no master or tiers.

## Clock measurement between engines — 2026-12-01

- First step of the approved Playback clock plan: measure before building.
  Each playing speaker asks its stream's sender for its clocks every 250 ms
  on the media connection (`BATQ`/`BATR`, `native/audio_engine/core/net.h`),
  as an NTP exchange. Arrival times are taken in libjuice's receive callback.
  Both the host clock and the UTC-mapped Session clock are carried.
- The speaker keeps about a minute of samples and reports round trips, the
  sender's Session clock minus its own (from the lowest round trips), host
  clock drift, and the offset spread around that drift. They reach
  diagnostics as `transport.timing.*` for the stream with the most samples.
  Like NACK, the probe is unauthenticated: a forged packet only distorts
  the measurement.
- Found while reading the code: a packet's measured need is the receiver's
  Session time minus the sender's capture time, so a UTC disagreement between
  two Devices goes straight into the automatic Response time.
- `audio-engine-sync.escript` now checks the probe. Its three engines share
  one host clock: the probe found offsets of 18 µs with a best round trip of
  164 µs and a spread of 17–19 µs over 14 s. Unit tests unchanged (one
  existing `ba_media_session_tests` failure). Not yet run between the Mac
  and the iPhone.

## Devices rejoin after losing neighbours — 2026-12-01

- Found in a live Session: after a Wi-Fi drop the Web Mac Device lost every
  path and stayed alone (`no_neighbours`), keeping a Response time setting
  22 hours old. Neighbour search ran only during the eight-second startup,
  so lost paths were never replaced on either side.
- `ba_session` now reruns the join procedure when a neighbour path drops
  after startup, when the path worker restarts, when a Reception reconnects
  to an isolated Device, and on a growing timer (5 s to 60 s) while isolated.
  A rejoin tries the held Reception contacts first and fetches a fresh sample
  when they are used up. Reception replies now put the newest contacts first.
  The status stays `no_neighbours` during later searches instead of switching
  back to `searching`.
- The neighbour integration test now restarts the path worker on two
  connected Devices at once. They reconnect with the fix and stay apart
  without it. Real Wi-Fi drops and iPhone screen-lock behaviour are not yet
  checked.

## Device list shows connections made during this app run — 2026-12-01

- The Session card lists Devices after an accepted gossip link or an established
  native audio connection. It keeps their rows after disconnect and displays
  the local Device separately. Connection history lives in runtime memory for
  each Session and resets when the app restarts.
- The core compiled and the loopback integration passed, including retention
  after disconnect and clearing on restart. All 29 Web state tests passed.
  The native audio connection path still needs a manual check.

## Forwarding stops when a wish is answered — 2026-12-01

- Topics define `always` or `until_handled`. A grant holder that grants or
  declines immediately sends its answer before the forwarding decision.
  The answer identifies the wish by revision. Devices that know the answer
  omit the old wish from forwarding and from greetings. A fresh wish stays
  open. A Device that takes a join attempt starts the callback and stops the
  walk. A Device that cannot take it can pass it along one more hop.
- Reception samples all currently known mailbox advertisements, including
  recently disconnected entries. A Device that remains isolated can ask
  for one fresher sample during startup and still tries at most eight
  contacts. The completed startup counts are available to the load probe.
- Passed 39 focused BEAM tests, four Reception tests, and the privilege
  and neighbour startup integration tests on loopback. The 16-Device run
  reached all 16 and delivered chat to all 15 recipients. The 100-Device
  run reached all 100, completed every signed exchange within 5.44 s, and
  delivered chat to all 99 recipients within 16 ms. This run does not
  establish the cause of the earlier miss or verify real-network behavior.

## Device records stay between neighbours — 2026-12-01

- Device facts, presence and playback status travel directly from their author.
  A new neighbour gets this Device's own facts and the live river records.
  When a link closes, its remote Device records and playback status are cleared.
  Session records such as publications, privileges and chat still use the river.
- Moved the signed record format and schemas into `ba_gossip_record` and
  application dispatch into `ba_gossip_events`. `ba_gossip` still owns the
  record store and transport decisions.
- All 39 focused tests passed, including rejecting relayed Device facts and
  clearing them when a link closes. The Session membership test passed on
  loopback. A 16-Device loopback run completed all signed exchanges and
  delivered chat to all 15 recipients. Devices need the updated topic scope
  to exchange Device facts. Real-network behavior remains unverified.
- The 100-Device loopback run did not pass. All 100 accepted the invitation,
  99 completed a signed exchange, and 99 were reachable from the chat
  sender over UDP. The same Device missed both the signed exchange and the
  chat. The other 98 recipients received chat within 14 ms. The UDP graph
  had 512 neighbour entries across the 100 Devices, counting both directions.

## Shared handling for gossip and addressed records — 2026-12-01

- The topic definition now sets delivery and retention alongside validation
  and lifetime. Sending and receiving both use that policy. Stream setup
  and read answers use the same local signing path as retained records.
- First-contact and callback ICE records use the same verifier, revision
  history, and path handler. The introduction envelope supplies the return
  route. Join promises, neighbour decisions and ordinary addressed relays
  share the record verifier. Stream setup and read answers use the same
  topic dispatch as other records. The wire format stays the same.
- All 28 focused tests passed, including duplicate ICE records arriving by
  different routes. The loopback startup test passed, including a callback
  from a Device detached from Reception.

## Startup neighbour discovery — 2026-12-01

- Joining and reopening use one eight-second round. Try recent neighbour IDs
  first, then sample up to eight possible contacts from Reception when needed.
  Start contact attempts one second apart and exchange fresh ICE details.
  Only accepted neighbour IDs are saved. The default discovery target is four,
  with room for inbound neighbours after reaching it.
- A first contact can forward a signed join promise along a short walk. A
  matching Device returns ICE setup along that route. Matching accepts all
  candidates with room. The old lookup loop and selection from Session-wide
  Device records are gone. Ongoing neighbour maintenance is deferred.
- The core and the changed Reception Erlang module compiled. The 27 focused
  EUnit tests passed. Loopback integration covered the startup deadline,
  first link, a callback from a Device detached from Reception, saved-neighbour
  fallback and the existing Session membership flows. A 16-Device loopback
  run exchanged signed records on all 16 (last at 1.44 s) and delivered chat
  to all 15 recipients. Real-network timing, NAT behavior and larger runs
  remain unverified. The new introduction messages need updated Devices.

## Silence does not trigger discovery — 2026-12-01

- Removed Reception lookups triggered by quiet Devices. Discovery still retries
  while the active neighbour view is empty; local periodic refresh is unchanged.
  A crash is no longer detected by polling Reception for a silent Device, so
  its presence can remain stale until another observation or path change.
- Compiled and ran `ba_session_view_tests`: 3 passed. No live Session test.

## Requests are gossip records; new paths are greeted — 2026-12-01

- One way, as the owner asked: privilege requests, answers, kicks, Kick
  everyone, rename and Response-time requests and playback control are now
  river records every Device keeps (`wish:<what>`, `privilege:<name>`,
  `kick`, `kick_everyone`, `playback_step`, `playback_result`). Only the
  Device a record is about acts on it, by a pattern-matched `deliver/1`
  clause. Removed: `ba_request_board` and its separate JSON signer, the
  addressed `privilege`, `ended`, `rename_request`, `response_request` and
  playback request kinds, `ask_holders` and `request_now`. Fixed by it: a
  request could show as granted everywhere while its Device never took the
  privilege (lost addressed message). Addressed messages remain only for
  ICE path setup, stream setup and Inspect reads.
- A topic can be marked news (every record is new even with the same value:
  asking again after a decline) or now-only (a kick signed before this run
  is not followed).
- Greeting: when a direct path newly connects, each side sends the other
  every record it keeps that is still in force. Found while testing: a wish
  sent while its only path led to a Device not yet connected onward never
  reached the grant holder, and Devices that join or restart learned no
  earlier state (for example who is on air). This replaces the "no replay
  to late joiners" rule of this morning's river.
- Verified on this Mac: EUnit 189 tests, 0 failures (new: kicks before this
  run, wishes are news, answers kept by all and followed by their subject, a
  wish open until answered); DeviceWeb 7 tests; `session-membership`
  passed; `session-load.py --devices 16` passed. `session-privileges`
  passed 5 of 8 runs; it fails at line 141 when the restarted creator's
  direct paths do not reconnect within the test's 30 s wait (logged: its
  answer was made with no connected path). HEAD fails at the same stage.
  `session-gossip` stops at its public-Reception connection, before Session
  logic. Not tested: Kick everyone and playback control end to end
  (`session-kick` and the Mac playback path).

## Session gossip is a forward-once river — 2026-12-01

- `ba_gossip` no longer sends digests or summaries, repairs range gaps,
  replays old records or pulls chat history (`ba_reads` read `chat` is
  gone). A new record enters the river once; a Device that accepts a newer
  revision forwards it once over UDP to its other neighbours. A lost record
  stays lost. See [ARCHITECTURE](ARCHITECTURE.md#session-gossip-the-river).
  Present-tense docs that still described digests or anti-entropy were
  corrected; PLAN 4b/4c keep the history under a banner.
- Fixed the 16-Device chat miss: the river forwarded only to a Device's own
  active view, though direct paths are two-way. A late joiner that nobody
  else's full, sticky view picked could send but never heard (one of 16
  missed chat with normal ICE). The river now forwards over every connected
  direct path (`ba_direct_path:connected/0`), as HyParView's symmetric active
  view does; the load probe reports the same edges.
- Verified on this Mac: `ba_gossip_tests` and `ba_direct_path_tests`
  passed (25 tests, including the new two-way forward). Before the fix,
  `session-load.py --devices 16` failed with normal ICE (14/15 chat). After
  the fix it passed once with `--loopback-ice` and three times with normal
  ICE, with all 16 Devices reachable each time. `--devices 100` (normal
  ICE, 24 GB / 10-core Mac) passed: boot 4.9 s, 100/100 joined and
  exchanged (last 9.8 s after start), 1526 connected paths counted from both
  ends (about 15 per Device), chat 99/99, last delivery at 25 ms.
  `--devices 800` on the same Mac failed twice, both times right after all
  800 booted: one probe command missed the driver's 20 s reply limit. A
  freshly booted VM is resident at about 70 MB (13.4 GB for 193 VMs). From
  about 580 VMs macOS swapped (swap 2.3 → 9.3 GB), the 5 s memory sampler
  itself stalled for 60 s, and the timeout followed. This is a test-host
  memory limit, not a Session result. Not yet shown: more than 100 Devices,
  1000 Devices,
  and loss on a real network (nothing repairs it, by design).

## Audio receiver wakes for changes and deadlines — 2026-12-01

- Removed the Erlang receiver's regular 250 ms sweep. Control events drive
  subscription restore and activity updates. One timer covers work that is
  due: setup resend while unanswered, eligible restore retry, or publication
  lapse. Gossip notifies audio after storing a kept observation; a newer
  positive observation or publication revision can cancel the lapse.
- Resume still requires a fresh clock read. Native output hold is reapplied
  when the engine changes, so an open iPhone output can be held during a
  reconnect. No change to native audio, the wire format, or permission checks.
- Verified on Linux: 42 focused tests passed, including idle receiver,
  resend/cancel, publication lapse, resume gate and control-side output
  hold. Membership, parallel Session and app reconnect smokes passed.
  Full EUnit: 191/194, with the same three baseline failures (two Unix socket
  permission errors and one platform-capability expectation). The local
  direct-gossip smoke timed out waiting for an ICE path on both the previous
  and updated code. Physical output and locked-iPhone reconnect were not tested.

## Engine no longer stalls 5 s when the network goes — 2026-11-30

- Cause found: `disconnect` ran libjuice's `juice_destroy` on the engine's
  command thread, and it joins the agent's STUN/TURN host-name resolver.
  With the network gone that lookup takes about 5 s, and every engine
  command waited behind it. `Ice::close` now destroys the agent on its own
  thread; the connection leaves the map first, so nothing sends on it, and
  Erlang ignores late events for a connection it closed.
- Reproduced on this Mac with a STUN host under `.local` (no answer for
  about 5 s): `disconnect` took 5007 ms before, 0 ms after. Kept as
  `tests/macOS/engine-disconnect.escript`. audio-engine-sync and srtp-rejoin
  pass with the rebuilt engine. The iPhone builds the same core; it needs an
  app rebuild to get the fix (manual pass).

## Media connections switch make-before-break — 2026-11-30

- A network change (receiver) or a new endpoint (provider) no longer closes
  the media connection carrying the stream. The new ICE connection is set
  up beside it; when it connects, the provider routes the stream to it
  (`add_peers`) and only then closes the old one. An old connection that
  fails first closes at once; a third change closes the oldest. The engine
  receives by SSRC from any connection, so no native change was needed.
- Verified: EUnit passes, with new `ba_media_session_tests` (old kept until
  the new connects, stream moves before the close, failed old closes, third
  change). audio-engine-sync, srtp-rejoin, session-gossip and
  session-reconnect smokes pass. Not measured: the audible gap on a real
  Wi-Fi to mobile data switch (added to the manual pass).

## Gossip paths set up again at once on a network change — 2026-11-30

- `network_changed` (from the iPhone and Mac hosts) now also reaches
  `ba_direct_path` in every Session (and the audio receiver in every
  Session, not only the current tab). The controlling side restarts and
  offers again; the controlled side closes its agent and opens a fresh one,
  whose credentials answer nothing, so the controller restarts and offers
  once (`answer/3`). Paths that had failed open afresh.
- First version: the controlled side restarted its own agent and kept the
  remote credentials. A trace showed the controller then stuck in
  `checking`, and the new smoke step failed 2 of 5 runs. With the fresh
  agent, both directions were connected again in about 2 s, whichever side
  changed.
- Verified: EUnit 183/183 (new: a controlled side that starts over gets a
  new offer). session-gossip-smoke now sends `network_changed` and waits for
  both paths to carry datagrams again: passed 3 of 3. Other smokes below.

## Mac app reports network changes — 2026-11-30

- `NetworkPathWatcher` (OpenSoundKit, `NWPathMonitor`) reports any change of
  the usable path, whatever the network, and the Mac host sends
  `network_changed`. OTP then replaces its Reception connections and wakes
  its media workers, as on the iPhone. The iPhone keeps its own equivalent
  monitor for now.
- Verified: `swift build` of OpenSoundKit and a type-check of the Mac app
  sources (the same swiftc steps as macOS/build.sh). Not run in the app.

## Relays through a neighbour instead of Reception — 2026-11-30

- Owner: Reception is only for the first connection to one Device. Records
  for a Device without a direct path (path and stream setup, requests,
  answers, gossip records) now go to the connected neighbours as `relay`
  messages. A neighbour passes them on over its own path, one hop only,
  with no Reception and no further relay; the records prove themselves. A
  digest or summary to a pathless Device waits while other neighbours are
  connected.
- Reception still carries the first connection to a Device: while this
  side's first path to it is set up (`ba_direct_path:setting_up/1`), to a
  Device whose gossip came through Reception in the last 30 s (answered the
  way it came), when no neighbour is connected, or when a wrapped message
  would exceed one datagram. The first version relayed during path setup
  too, and four Session smokes failed: a newcomer was not reached.
- Verified: EUnit 182/182 (new: records relayed, digest waits, Reception
  unused while a neighbour is connected, the neighbour passes records on);
  all 14 Session and CLI smokes pass.

## Speaker follows the Session; a press takes it over — 2026-11-30

- Owner: when a Device goes off air, the others' speakers turn off unless
  someone else is still on air, and turn on again by themselves when someone
  goes on air, as long as the person has not touched them. A press on the
  speaker or mic button sets that use to Ask: the person is in control.
- Subscriptions already closed with the publisher's offer. On Always with no
  offer, the page now shows the speaker off ("plays by itself when a Device
  goes on air"); a press then turns it on and takes it over.
- `ba_device_config:take_control/2`, from `speaker_mute` and
  `microphone_live`, stores Ask for that use (kept even while consented;
  other choices unchanged). Turning it on also gives the consent, so the
  person is not asked to approve their own press. `policy speaker always`
  unmutes the speaker.
- Verified: EUnit 181/181 (new take-control test); web tests 40/40 (idle
  speaker); smokes cli-api (updated: unmuting now consents and sets Ask),
  cli-config, cli-session, desktop-web, DeviceWeb EUnit. Not checked in the
  apps.

## Nothing waits on the engine — 2026-11-30

- Owner: with Wi-Fi off, typing in chat froze for 20–30 s. The iPhone log
  showed three snapshots of about 5 s each (`ba_device_state` waiting on
  `ba_audio_receiver`). The receiver started a media worker synchronously,
  and the worker's init waited on an engine `connect` that took 5 s with
  the network gone (and then crashed on the timeout). Every window waited
  in turn.
- `ba_media_session` connects in `handle_continue`, after init. An engine
  that does not answer is asked again a second later, with no crash; the
  setup timeout still ends an attempt. The provider applies the listener's
  description once it has a connection. Play/pause reach the worker as a
  cast, so the receiver never waits on the engine.
- Verified: EUnit 180/180. Not yet checked on the iPhone. Whether this also
  explains the frozen text field is to be seen. The engine's own 5 s is open
  (PLAN Known issues).

## Chat: history handed over once, additions to the page — 2026-11-30

- Owner: no chat history should circulate; chat is ephemeral (never saved,
  ends with the Session) and kept minimal.
- A chat line takes part in the gossip digest exchange only for its first
  60 s (`ba_gossip:synced/2`), enough to repair a lost datagram. After that it
  stays in this Device's memory (an hour at most) without crossing the
  network again.
- A Device that joins asks the first Devices it meets, one at a time and at
  most three, for their history (`ba_reads` read `chat`). It gets the newest
  signed lines that fit one read (about 20 kB), checked as records.
- The page gets chat as `chat` events with `add` and `remove`, not inside each
  view (`ba_view_stream`). The Apple bridge passes each one through without
  coalescing, and the page keeps its lines across views (`applyChat`).
- Verified: EUnit 180/180 (new: chat leaves the digest after a minute;
  history handed over and checked; additions computed). Web tests 40/40 (new
  `applyChat`; a stale `revoked` assertion removed). Swift builds. Session and
  CLI smokes pass (session-gossip on a rerun: Render's Reception was asleep).
  Two CLI Devices: a line written, then a Device joined 70 s later and had the
  line 2 s after joining. Not checked in the apps.

## Neighbours introduce neighbours; Reception on demand (PLAN 4c steps 4–5) — 2026-11-30

- Active view (`ba_session:select/5`): at most 8 neighbours get gossip and
  direct paths. The passive view is every known Device: met in gossip, found
  through Reception, or author of a `device` promise. A neighbour silent for
  30 s with no connected path is replaced at random and kept out for 5 min
  unless heard again. Audio contracts still cover every known Device
  (`contacts` in the Session view).
- Reception lookups only while the active view is empty (at once, backing off
  to 30 s), or when a present Device is silent for 10 s (at most every 10 s).
  The 2 s polling is gone.
- Presence: heard in 30 s, a connected path, or listed by a recent mailbox
  look. Gone at once on `here: false`, which Leave and shutdown promise (new
  self topic `here`). Gone when a later mailbox look misses it (a crash, about
  10 s). Reception's push presence was tried and dropped: it is per
  connection and outlives Leave.
- Verified: EUnit 177/177 (new: active view selection, replacement and
  cool-down). Session and CLI smokes pass. During development they showed
  that presence needs the `here` promise (Leave) and the suspicion lookup
  (crash), and caught a crash on a never-heard Device. Not checked in the
  apps; mixed builds would still see each other, but older ones keep
  polling.

## Stream setup direct between two Devices — 2026-11-30

- Owner: stream setup concerns only the listener and the publisher, so it is
  no longer gossip. `ba_gossip:direct/3` sends a signed record (`listen:`,
  `stream:`, and the read `answer:` blocks) only to its subject; neither side
  keeps or passes it on. The listener resends its endpoint every second until
  answered, the publisher repeats its kept answer, and a closed attempt is
  answered `closed` again; older messages are ignored by revision.
- Verified: EUnit 174/174; smokes session-gossip, session-membership,
  session-privileges and cli-session pass (session-gossip passed on its
  second run: the shared Render Reception took over 25 s to wake). Not yet
  heard with real audio; every Device must run this build.

## One messaging path, steps 5–6: reads in blocks, link protocol removed — 2026-11-30

- Reads of another Device (`ba_reads`): a `request:` record of kind `read`
  (capabilities with or without metrics, or an inspect log chunk), answered
  in `answer:<id>:<n>` blocks of at most 720 data bytes. The blocks are signed
  records sent only to the requester, never kept or passed on; an incomplete
  read is asked once more after 2.5 s. The Inspect consent decides, as before.
- Removed: `ba_session_control`, `ba_session_control_protocol` (about 700
  lines) and their tests, the `session_control` Reception type, and
  SESSION_CONTROL_PROTOCOL.md. Requests go straight to gossip, and
  `ba_requests` validates each kind and checks no rights. The Session view
  is now session, invitation, join, envelope and neighbours (no policy,
  members, defaults, removed, routes or until); the `revoked` state is gone.
- Log noise: audio captures and routes that stop with their owner end with
  `{shutdown,owner_down}` (an orderly stop, no crash report) and a debug line.
- Owner: Windows page zoom is good.
- Verified: EUnit 173/173 (the link protocol's tests went). Smokes
  session-gossip (renamed from session-control, with forged and uninvited
  records refused and a read across real Reception), membership,
  crash-chat, device-label, peer-admission, privileges, kick, reconnect,
  restart, parallel-sessions, cli-session, cli-api, cli-session-memory,
  naming, DeviceWeb EUnit and desktop-web-instances all pass. Two CLI
  Devices: a log read without Inspect consent was refused; with consent a
  20 KB log arrived in 0.64 s with an identical checksum. Not checked in the
  apps; every Device must run this build.

## Owner test of step 4, the Apple bridge and Device names — 2026-11-29

- Owner retest with the coalescing bridge (iPhone 12 mini, Wi-Fi off): the
  UI still froze, now for about 15–20 s, and then recovered on its own. A
  chat line reached the Mac about 5 s late. Audio returned about 45 s after
  Wi-Fi went off, this time without Leave. The cause of the freeze is not
  known yet; the iPhone's log is not read.
- iPhone and Mac logs of that retest (read with the CLI): the iPhone saw
  the change at 22:30:53 and again at 22:31:13 (mobile data up), and made
  an ICE restart each time. The Mac heard nothing of either: its stream
  failed ICE at 22:31:22 and took the iPhone's next attempt at 22:31:52.
  The iPhone's `network_changed` only wakes its media workers. Reception is
  not reconnected, so its records wait on a dead TLS connection until that
  times out. This is PLAN Next 1's "Signal at once", now measured: about 60 s
  for audio and 5 s for a chat line. The UI freeze is not explained by
  these logs, which have no entries during it. The view loop
  (`ba_view_stream`) and each snapshot part (`ba_device_state:safe/2`) now
  log a warning when they are slow, so a retest names what the UI waits
  for.
- Second retest with the timing warnings (iPhone 12 mini, Wi-Fi off at
  22:46:48): the UI hung, then everything worked; no crash. The iPhone log
  has no slow-view or slow-snapshot warning during the hang, so the BEAM did
  not hold it up. Reception reconnected at 22:47:31 (a new TLS connection),
  43 s after Wi-Fi went off, and music returned after that.
- Likely cause of the hang, in the web app: the core keeps chat as a rolling
  window (200 lines, 100 debug lines). The page rebuilt the whole chat
  whenever a line left the window, and again when the snapshot's Session
  field blinked during a rejoin. With debug lines shown and streaming in, it
  rebuilt hundreds of nodes over and over. Now lines that leave are removed
  one by one, and only another Session slot starts over. Checked: Node tests
  39/39. Not yet checked on the iPhone.
- Reception on a network change: the host's `network_changed` now
  replaces every Reception connection at once (`ba_reception_sup:
  network_changed/0`, no backoff), instead of waiting for TCP to give up (43
  s measured). Checked against the shared Reception: reconnected 239 ms after
  the change; EUnit 200/200. Only the iPhone host sends `network_changed`
  today; the Mac and Windows hosts do not (PLAN Next 1). Not yet checked on
  the iPhone.
- Owner: playback on the iPhone (Bluetooth output) clicks for about 10 ms
  roughly once a minute. The engine logs no event per click; its counters
  show 9 jumps (re-positions: a gap over 5 ms between output callbacks'
  presentation times, or an error over 20 ms) and 32 late packets over the
  session. Which one a click is has not been told apart yet.
- The clicks were Automatic Response time (owner): monitor jumps matched
  each audible jump, about two a minute while the measured value wandered
  between 424 and 467 ms; none in minutes at a fixed 2 s. Every new value
  was requested, and the engine re-positions when the change exceeds its
  20 ms jump limit. Automatic now follows the measurement only outside a
  band: up beyond 10 %, down below 75 % (`ba_response_time`). Checked:
  EUnit 201/201 with a new band test. Not yet heard on the devices. A later
  option: the engine slews delay changes instead of re-positioning.
- Owner, after rebuilding with all of the above: playback feels very
  solid; a Wi-Fi drop on the iPhone recovered in about 15 s, and the app
  hardly hung. Retesting.
- Engine fades (owner: every timing change goes through the mixer, fading
  out and in). Built in the core, so all platforms get it once rebuilt:
  re-position forward crossfades (a tenth of the skip, 20–100 ms); back by
  more than 20 ms fades out, waits silent and fades in where it stopped;
  speakers fade in on start and out before stop/replace; gain and the mix
  share ramp over 20 ms. Checked on the Mac: `audio-engine-sync.escript`
  passes, with and without 5 % loss (about 21 µs mean scheduling error). A
  variant changed one receiver's delay by +100 ms (hold path) and another
  by −100 ms (crossfade): one jump each, scheduling back to about 10 µs,
  no extra missing frames; a stop waited 8 ms for silence. Not yet heard,
  and the iPhone and Windows engines are not rebuilt.
- Found meanwhile: the runtime logged at debug level despite the intended
  info. Elixir's logger leaves the primary level at debug, and ex_ice wrote
  up to 100 debug lines a second (about 2 kB each) while a path failed.
  `ba_app` now sets the primary level to info after the dependencies start.
  Checked: EUnit 200/200; the Mac app's log after a rebuild should show no
  debug lines.

- Owner: audio plays on the step-4 build (Mac, iPhone 12 mini); the buttons
  work. Open from the same test:
  - Wi-Fi off on the iPhone: audio returned only after the iPhone left the
    Session and joined again. The Mac log shows its stream to the iPhone
    failing ICE 19 s after the path loss and a new stream over NAT about a
    minute later; the iPhone's own log is not read yet.
  - Pressing ON AIR/OFF AIR many times quickly left playback stuttering
    until one more press.
  - The UI froze after Wi-Fi off and a rejoin, when the chat's text field
    got focus.
- OpenSound Apple bridge (`DeviceWebView.swift`): views waiting for the page
  are coalesced, so only the newest per Session (and of the Session list)
  is delivered. They travel as JSON text that the page parses, not as an
  object WebKit converts on the UI thread. This is the likely cause of the
  freeze (a backlog of full views, each carrying the chat history); not
  yet confirmed on the iPhone. Windows uses DeviceWeb's event stream and is
  unchanged. Checked: `swift build` and the OpenSoundKit tests.
- Web app: a Device name whose second part refines the first ("iPhone |
  iPhone 12 mini | F2447ECC") shows that model ("iPhone 12 mini ·
  F2447ECC"); host names such as a Mac's stay hidden. Checked: the web
  app's Node tests, 39/39 (after the owner reinstalled Homebrew's Node).

## One messaging path, step 4: stream setup as gossip promises — 2026-11-29

- A listener promises `listen:<source>` to the publisher (incarnation,
  attempt, ephemeral key, compact ICE); the publisher answers
  `stream:<source>` (attempt, wrapped stream key, SSRC, rate, position,
  packet index, compact ICE) or refuses/closes that attempt
  (`ba_stream_format`, `ba_audio_receiver`). Pause follows the publication
  promise; the `state` message is gone.
- Removed: the link lease and its renewals and deadlines in stream contexts,
  the 10 s hellos (`maintain_links`), `subscribe`/`accepted`/`rejected`/
  `close`/`state`, and the link protocol's `stream.message` channel
  (`audio_message`, `audio_context`, audio link events). The step-2 size
  logging is removed too; an own record that cannot be signed is now logged.
- ICE descriptions travel as the best 8 candidates in compact form (this
  Mac: 108 bytes instead of 384).
- Verified: EUnit 200/200; smokes session-control, session-restart,
  session-reconnect, parallel-sessions, cli-session, DeviceWeb EUnit, naming.
  **Not verified with real audio:** a local two-Device CLI test stopped at
  macOS System Audio Recording permission for the CLI helper. Every Device
  must run this build.

## One messaging path, step 3: addressed records straight to their subject — 2026-11-29

- A record addressed to one Device (`path`, `request:`, `kept:`) is pushed
  at once to its subject as well as to the neighbours, on the direct path or
  through Reception (`ba_gossip:targets/3`). It is still kept and spread, so
  digests repair a lost datagram.
- Verified: EUnit 201/201 (new: an addressed record reaches a non-neighbour
  subject once); Session smokes privileges, kick, membership, peer
  admission, control and reconnect. The one-hop case to a Device outside the
  neighbour sample is covered only by the unit test.

## One messaging path, step 2: stream setup sizes — 2026-11-29

- `ba_media_session` logs what each stream setup message would weigh as a
  signed `stream:` record ("Stream setup size" in `runtime.log`); temporary,
  removed in step 4.
- Measured on this Mac with the engine alone: ICE 384 bytes, 4 candidates;
  records 761 (`signal.endpoint`) and 871 bytes (`signal.stream`), limit 1090.
  The Mac app streaming to the iPhone: `signal.stream` 927 bytes, ICE 449
  bytes, 5 candidates. Too little margin, so step 4 sends candidates as compact
  fields. iPhone (Wi-Fi + mobile data) and Windows not measured yet.
- Verified: EUnit 200/200.

## One messaging path, step 1: the registry — 2026-11-29

- [ONE_MESSAGING_PATH.md](ONE_MESSAGING_PATH.md) written and approved.
- Scoped processes are named `{Scope,Name}` in one local Elixir `Registry`
  (`ba_registry`, the first child of `ba_sup`) instead of `global`, which is
  for distributed nodes. `ba_session_scope:all/1` lists one name across
  scopes (chat handler, device handlers); without a running Registry
  (unit tests without `ba_sup`) there are no scoped processes. `elixir` is
  listed in `ba_core.app.src`.
- Verified: EUnit 200/200, DeviceWeb EUnit, parallel-sessions, crash-chat and
  session-kick smokes. Not checked: packaged apps (Mac, iPhone, Windows). The
  Windows build still does not fetch Elixir (PLAN 4c), so it needs that
  already.

## Cleanup pass after the refactor — 2026-11-29

- xref: `ba_chat:notice/3` removed (dead since `notice/4`); exports used only
  inside their module dropped. The other unused-export warnings are entry
  points, supervisor MFAs, dynamic executors or test APIs.
- The UI snapshot's `passport` field (pre-4d, stripped before any UI used it)
  removed; tests no longer use v5 links or old privilege spellings.
- Docs: removed SESSION_CONTRACT, TEST-TRIAGE-2026-11-19,
  WEBRTC_OUTPUT_TIMING, WINDOWS-AUDIO-2026-11-18, AUDIO_NETWORKING (outdated,
  unlinked or superseded); fixed retired names (wire spellings,
  `moderator_requests`, the default Session, v5), broken links and
  an AUDIO_ENGINE anchor; NAMING rewritten to current names; CODE_LAYOUT now
  describes the layout as it is. SESSION_CONTROL_PROTOCOL is marked partly
  outdated and RECEPTION_PROTOCOL only had names fixed: both need a rewrite
  (PLAN Backlog). Removed `builds/intermediates/erlang` (output of the removed
  root config).
- Verified: full suite (session-control against a local Reception), naming
  check.

## Code layout: standard homes for separate components — 2026-11-29

- After a review against common conventions (owner chose 1–3): `src/` holds
  only ba_core's Erlang. The C++ engine is `native/audio_engine/`, DeviceWeb
  `src/webapp/`, the Reception `services/reception/` (Render `rootDir`
  follows). The root `rebar.config` sets `project_app_dirs` to `.` so rebar3
  does not take `apps/*` as part of this project; `src_dirs` is `src`.
- Audio's own observations moved to `src/audio/diagnostics/`
  (`ba_audio_diagnostics`, `ba_audio_observer`); `network/communication` →
  `network/protocol`.
- PLAN item 6 notes two standard replacements for later: a maintained local
  registry instead of `ba_session_scope`'s `global` names, `telemetry` for
  metrics.

## Code layout steps 7–9 — 2026-11-29

- Step 7: `ba_app_session` → `ba_device_state`, `ba_contacts` →
  `ba_saved_sessions` (settings key `saved_sessions`; the per-Session store
  record `saved_sessions` → `held_privileges`). Migrations removed: the import
  of old binary files into settings.config, the saved Devices/groups
  migration, store version 1; a record in any other format is dropped.
- Step 8: `ba_engine_media_session` → `ba_media_session`, `ba_device_audio` →
  `ba_audio_worker`, `ba_audio_stream_protocol` → `ba_stream_format`,
  `ba_session_monitor` → `ba_monitor`, `ba_session_log_h` → `ba_crash_notices`.
- Step 9: privileges travel by their names (`grant`, `on_air`,
  `kick_everyone`; were `owner`, `stream_publish`, `end_session`); the link
  protocol's rights are only the member defaults; the policy key
  `moderator_requests` → `rights_requests` (web app too). Every Device must
  run this build; saved privileges in the old spelling are not recognised
  (a creator holds all again, others ask again).

## Code layout: audio, network, device, bridge — 2026-11-29

- Owner's grouping, all lower case: `src/audio/` (`engine/` Erlang owner,
  `streams/`, `native/` the C++ engine with `core/` and `platforms/`),
  `src/network/` (communication, gossip, reception, invitation,
  authentication), `src/device/` (its own modules plus configuration, clock,
  requests and monitoring: every Device can monitor), `src/bridge/` with
  DeviceWeb as `bridge/web/` (the bridge for browsers: it serves the web UI and
  the Device API over HTTP; its own build so the core ships without Cowboy),
  `src/cli/`, `src/reception_service/` and `src/styles/` (was Branding: logo
  now, shared tooling styles later).
- Build scripts in both repos, Dockerfile, render.yaml, the Xcode project and
  the docs follow. **Render:** `rootDir` is now `src/reception_service`.

## Code layout: flat src, configuration, CLI — 2026-11-29

- Owner: no deep nesting. The runtime's parts are folders directly in `src/`
  (lower case), separate components keep capital names (`AudioEngine/`,
  `CLI/`, `Services/`, `Branding/`). The root `rebar.config` builds ba_core
  from an explicit list of part folders, so DeviceWeb and Reception keep their
  own builds; unit tests moved to `test/`; the build output stays in
  `builds/intermediates/control`.
- New `configuration/`: what every Device restores at start (`ba_settings`,
  `ba_device_store`, `ba_device_config`, `ba_contacts`).
- The CLI is `src/CLI/` (launcher plus its Erlang modules); `src/Tools` is
  gone. The native bridge pieces (`ba_beam.c`, identity storage) are
  `src/bridge/platforms/`.
- Removed: `src/control/_build` (a stale build from before `base_dir`) and the
  old root `rebar.config`/`rebar.lock`, which still named Reception as an
  Erlang app. Scripts in both repos, the Xcode project and the docs follow.

## Code layout step 6: membership split — 2026-11-29

- `ba_session_membership` → `invitation/ba_session`: one process for this
  Device in one Session (link context, Reception, neighbours, publishing).
  Its logic is split into `requests/ba_privileges` (was
  `ba_session_privileges`: asking for, giving, taking and declining
  privileges, promises, the request board's answers) and
  `invitation/ba_session_records` (Session name, Response time setting).
  Callers say `ba_privileges:request/give/take/decline/set` and
  `ba_session_records:rename/set_response_time`. Two processes would only add
  messages and state copies, so the state keeps one owner.

## Code layout step 5: gossip, communication, requests names — 2026-11-29

- `ba_session_gossip` → `ba_gossip`, `ba_session` → `ba_join`,
  `ba_session_chat` → `ba_chat`, `ba_direct` → `ba_direct_path`,
  `ba_device_request` → `ba_requests`, `ba_session_board` →
  `ba_request_board`, with their tests. No wire or behaviour change.

## Code layout step 4: invitation, no default tab — 2026-11-29

- `ba_session_passport` → `ba_invitation`: v6 links only (v5 parsing and
  encoding removed, secrets are 128 bits), `permission/1` removed (default
  rights are atoms in membership). Bounded JSON (`decode/1`, `exact/2`) moved
  to `communication/ba_json`.
- The unscoped "default" tab is gone. `ba_sup` no longer runs a Session of
  its own; `ba_sessions` keeps at least one tab, each in its own scope, and
  the CLI, its monitor, the Mac and iPhone bridges and the test probe go
  through it (`ba_sessions:disconnect_all/0` on quit). A Session saved in the
  old default scope does not come back: join it again with its link.
- Tests follow: EUnit's Session workers run without a scope as units, the
  probe and smokes use the first tab, the reconnect test finds the saved
  Session in its tab folder. Windows tests changed but not run here.

## Code layout step 3: clock — 2026-11-29

- `ba_session_clock` → `ba_clock`, `ba_session_clock_mapping` →
  `ba_clock_mapping`, `ba_session_clock_sup` → `ba_clock_sup`, with their
  tests: each Device reads UTC itself, so the clock is not a Session's.

## Code layout: communication, requests, authentication — 2026-11-29

- Owner's split (2026-11-29): `gossip/` holds how messages behave (records,
  rules, anti-entropy, timing, join and leave, chat); `communication/` how
  they are formed, sent and received (`ba_cose`, `ba_hex`, `ba_direct`, the
  link protocol); `requests/` how every request is handled
  (`ba_device_request`, `ba_session_board`, `ba_session_privileges`), while
  `device/` keeps how this Device answers; `authentication/` who wrote a
  message and whether it holds the link.
- New `ba_authentication` takes the Device key pair from `ba_device_store`
  and the invitation key, join certificates, envelope key and signed documents
  from `ba_session_passport`, which keeps the link format, Session ID and
  mailbox. No wire or behaviour change.

## Code layout step 2: Reception — 2026-11-29

- `ba_session_desks` → `ba_reception`, `ba_relay` → `ba_reception_connection`,
  `ba_desk_connections_sup` → `ba_reception_sup`; the snapshot's `relay.desks`
  → `reception.connections`; messages `reception_event`/`reception_delivery`.
  "Desk" is gone from code, tests, scripts and the web app: invitations, the
  create command and settings say `receptions`, the CLI `--reception`.
- The service is `src/Services/Reception` (app `reception`, modules
  `Reception.*`, Erlang in `erlang/`), tests in `tests/Reception`, local
  builds in `builds/Reception/{mix,deps,release}`. Render builds from the
  repository, so it needs no build folder.
- **Wire change: deploy Reception together with every Device.** Only
  `/reception` is served (`/relay/v1` removed), the authentication domain is
  `beamaudio-reception/v1:` and the bind variables are `BA_RECEPTION_BIND` /
  `BA_RECEPTION_PORT` (render.yaml follows). An old Reception rejects new
  Devices and the other way round.
- Verified: the full suite (24 passed, 4 Windows/Chromium only); the one
  test that uses the public Reception, session-control, passes against a
  local Reception and needs the Render redeploy before it passes on its own.

## Code layout step 1: one folder per part — 2026-11-29

- All Erlang now lives in `src/control/src/<part>/`: bridge, device, gossip,
  invitation, clock, reception, audio_streams, audio_engine, monitoring and
  cli, with the runtime itself (ba_app, ba_sup, ba_runtime) at the top. The
  audio control moved out of `src/Audio/control`. `src/Audio` became
  `src/AudioEngine` with `core/` (C++ engine) and `platforms/` (OS audio
  layers); build scripts, the srtp test and OpenSound's Xcode paths follow. This is a pure move (`git mv`) with no
  renames or code changes. `rebar.config` `src_dirs`, AGENTS.md and the READMEs
  follow it. The plan for the remaining steps is in docs/CODE_LAYOUT.md.

## Chat debug entries, ask once per Device, UI fixes — 2026-11-29

- Chat: routine entries are debug entries, kept apart (100) and shown only with
  "Show debug messages" in Chat (off by default): presence, requests ("asks to
  go on air"), on-air grants, losses, "reports now playing", and workers that
  stop themselves for a reason of their own (owner_down, authorization_expired,
  engine_setup_timeout...). Crashes (badmatch, case_clause, timeout...) still go
  to Session chat for everyone. Today's chat.log had 120+ "stopped (error)"
  lines, all by design; the real ones were the 11:09 media crashes fixed above.
- Playback requests on Choose ask once per Device: an approval lets that
  Device's later requests through until the choice changes or the app
  restarts. Playback control moved under Approve for me, which now covers it.
- Reception view: a connection process that dies counts as disconnected at
  once (monitor plus a liveness check), and Forget no longer fails on a Session
  that is still closing in the background. Both were regressions from the
  morning's non-blocking work; the smoke tests had run against stale beams.
- Web app: ON AIR is red again (an id selector outranked data-look), row
  playback buttons no longer collapse the Session, Invite picks a joined
  Session instead of opening Create, a link copied here is never offered back
  as a join, session headers have a join/leave switch, "Request admin
  privilege". iPhones are named by model ("iPhone XR") since iOS 16 hides the
  user's device name.
- Verified: EUnit, DeviceWeb EUnit, WebApp Node tests, crash-chat,
  session-privileges/membership/kick/restart/control/reconnect/peer-admission,
  parallel-sessions, desktop-web-instances, srtp-rejoin. Not verified: the web
  UI by eye, the iOS app build (model names), anything on an iPhone.

## Playback survives reconnections in the background — 2026-11-29

- Found on a 2.5 h drive (Mac playing, two iPhones on mobile data), from the
  iPhone XR's runtime.log: at 13:09 the network changed twice within half a
  second; the provider's answer to the first new connection reached the
  second, the engine rejected it ("invalid ICE description") and the media
  worker crashed. Its exit stopped the speaker, the engine closed its output
  and released the iOS audio session; the next attempts failed with "audio
  session could not be activated" and crashed on an unhandled error. Then the
  log is silent for 76 minutes until the app was restarted at 14:25. Assumed,
  not confirmed: iOS does not let a background app reactivate the session and
  suspends an app that plays nothing, so no retry ran.
- Fixes: (1) a receiver ignores an answer its current connection rejects (the
  provider answers the newer connection too); (2) a speaker that cannot start
  retries every second (logged once per reason) until the setup timeout ends
  the attempt; (3) new engine command `hold_output`: the receiver holds the
  output open, silent, while a subscription is meant to play and its publisher
  is on air, so a new attempt replaces the speaker in place and the session
  stays active; a hold never opens an output; (4) the iPhone shell restarts its
  units when an audio interruption ends (call, Siri, other apps) and when the
  app becomes active, since iOS does not always send the end.
- Automatic Response time jumps on mobile data were not explained by the logs:
  setting changes are not logged. The policy (2.5 × weighted mean delay) does
  not see handover stalls of a second or more; 2000 ms played cleanly.
- Verified: macOS and iOS engines build, EUnit, srtp-rejoin,
  audio-engine-sync, session-reconnect. Not verified: anything on an iPhone
  (background reconnection, interruption resume); the iOS app not rebuilt.

## The invitation is the boundary; every record fits one datagram — 2026-11-29

- PLAN 4d. The signed policy statement is gone, with its ordering, `parent`,
  the re-applying of lost changes, the member and removed lists and every
  check of another Device's privileges. A Device promises the privileges it
  holds (topic `privileges`); only a Device that holds or held one makes the
  record. A `grant` holder gives or takes one with a `privilege` request the
  Device follows; a Device gives up its own directly. A kick is the `ended`
  request: the Device leaves and gives up its privileges, and may rejoin.
  Listeners play any publication; requests are no longer refused for the
  sender's rights. The Session name and Response time are Session records
  (`session_name`, `response_setting`); the newest revision stands, and
  membership reads its own latest write until gossip holds it.
- A Device saves its own lasting records (promises and Session settings it
  wrote, not addressed to one Device) and gossip puts them back, signed as
  they were, when its Session starts again. A newer record from anyone still
  wins. This replaces the saved statement for a Device that rejoins alone.
- PLAN 4c step 2: gossip signs and accepts no record over 1090 bytes, so a
  sealed message fits one 1200-byte datagram; nothing is split and nothing
  large goes through Reception. Chat lines hold 800 bytes (the web app's box
  too), board entries 830, a path promise 8 candidates and 640 bytes of them.
  Measured: an empty record seals to 364 bytes, a board request to 1134, a
  path promise with 8 candidates to 1136.
- Also fixed: board answers no longer need a verified grant holder, and an
  open request closes once its Device promises the privilege, so the board's
  `granted` entries are gone.
- Gone with the statement: a newly joined Device no longer introduces itself
  to a neighbour to fetch it, which also opened a control link as a side
  effect. A connect must wait until both Devices see each other at Reception,
  as the smoke tests now do (session-control-smoke relied on the side effect
  and failed on the slower public Reception).
- Upgrade: saved Session records from before 4d name the removed statement,
  which safe decoding refuses, so the membership process crashed on start.
  Such a `saved_sessions` record is now dropped with a warning, like an old
  saved connection; a Device that had saved privileges that way rejoins
  without them (a creator holds all again). Found on a real Mac app.
- iOS: the app stopped at boot since ex_ice (28 Nov): the iOS runtime is
  packaged from a fixed list, which lacked `cbor` and OTP's `compiler` (the
  `elixir` application depends on it). Both are packaged now, and the runtime
  check also fails the build when a packaged application's dependency is
  not packaged. Found by launching the app on an iPhone with its console.
- Checked: EUnit 202/0; the full catalog 25 passed, 4 unavailable, then the
  one failure (session-control on the public Reception) fixed and passing
  twice.
- Checked by hand (2026-11-29): Mac app, Mac web app and iPhone (mobile data)
  in one Session created after the change. The Mac app's system audio and the
  web app's microphone were heard on the iPhone, about 140 ms behind, with
  no errors shown. Media went through NAT (ICE), not relayed. The monitor
  showed 67540 missing packets against 29765 received on the iPhone, most
  likely while it switched from Wi-Fi to mobile data. The iPhone app crashed
  during that switch; restarted on mobile data it worked at once.
- iPhone stop explained (2026-11-29, from the app's runtime.log and
  ba_erl_crash.dump): during the switch `ba_session_desks:status` blocked
  over 5 s, so a UI snapshot crashed `ba_session_control` (restarted). Its
  error reports went to a console `default` handler, whose write failed with
  eio; the handler crash stopped `kernel` and the VM, and with it the app.
  `ba_bridge:file_log/0` had removed that handler, but Elixir's logger
  application (started for ex_ice since 28 Nov) adds it back. It is now told
  not to (`default_handler` false). Checked on the Mac that Elixir's logger
  no longer adds the handler; not yet rebuilt or checked on an iPhone.
- Idle load (iPhone felt warm after 30 min; not measured): the Mac and
  iPhone hosts polled a full snapshot every 0.5/0.6 s besides the page's own
  1.5 s poll, also in the background. The native timers are gone (OpenSound
  app hosts), the page's poll pauses while hidden, and Elixir's logger no
  longer raises the level to debug (`level` info). Compiled the Erlang only;
  the Swift and web changes are neither built nor checked in the apps.
  Still open: snapshots carry full chat history and are rebuilt from many
  synchronous calls on one scheduler; push on change instead of polling.
- Checked by hand (iPhone, 2026-11-29 11:00): Wi-Fi off during playback; the
  app stayed up and audio returned over mobile data. The UI froze about 18 s
  (11:01:58 network change to 11:02:16 new Reception connection), with no
  errors logged and no debug lines.
- Nothing waits, first step (PLAN Now 3): both bridges (`ba_ios:serve/1`,
  `ba_bridge:loop/0`) answered requests one at a time, so one slow snapshot
  held back every UI command; each request now gets its own process.
  `ba_session_control`'s snapshot no longer calls Reception status and
  membership inside the server (its `snapshot/0` adds them in the caller;
  the app uses `view/0`). `ba_relay` resolved the Reception host with iOS
  getaddrinfo inside its own process, unreachable for seconds during a
  network change; resolving now runs in a separate process with a 5 s
  limit. Checked: EUnit 202/0. Not built for or checked on the iPhone.
- `ba_session_desks` no longer calls its Reception connections: each
  `ba_relay` pushes connected/disconnected/presence/error (and the current
  state when a mailbox opens), desks keeps that view and answers status and
  send from it; frames go to a connected `ba_relay` as casts, which counts
  `send_dropped` if the connection went down meanwhile. A lookup waits for
  Reception in the caller (membership's worker), not in desks.
- Checked: EUnit 202/0; smoke tests session-membership, session-privileges,
  parallel-sessions and session-control pass. Not built for or checked on
  the iPhone.
- Remaining nested calls reviewed: receiver → control/membership, membership
  → gossip/desks, control → membership (at start) all reach processes that
  answer from their own state (gossip signs and hands datagrams to ExICE,
  whose `send_data` is a cast); peer reads already run in workers and
  request executors are casts. One more wait was on the UI path:
  `close_session` left and stopped the Session tree inside `ba_sessions`,
  holding every UI request meanwhile; that now runs in its own process.
  Checked: EUnit 202/0; parallel-sessions, session-kick, session-membership
  and session-restart smoke tests pass.
- Pushed views: DeviceWeb's event loop (look every 300 ms, send what changed)
  became `ba_view_stream`, shared by DeviceWeb (server-sent events) and the
  Mac and iPhone bridges (JSON lines with `type` session/sessions), looking
  every 500 ms. The page handles both the same way (`onViewEvent`) and no
  longer polls; OpenSoundKit forwards events in order as `opensound-event`
  and asks for the whole view again after a page reload; the iPhone sends
  `view_active` false/true on background/foreground, which pauses the
  stream and then resends everything. Replies no longer double as pushed
  snapshots. Checked: EUnit 202/0, DeviceWeb EUnit, desktop-web-instances
  smoke, OpenSoundKit Swift tests. Not built or checked in the Mac or iPhone
  app; the Node page tests could not run (Node broken on this Mac).

## Kick everyone replaces End Session — 2026-11-28

- By owner decision there is no "End Session" or "Destroy": the action kicks
  every Device, and anyone may rejoin with the permanent invitation link. The
  UI says **Kick everyone**; the privilege is `kick_everyone`, shown as
  "Can kick everyone". End, End Session, Destroy and moderator are retired
  words (TERMINOLOGY "Lifetime").
- Renamed for developers and the Device API: `ba_session:kick_everyone/0`,
  `ba_session_membership:kick_everyone/0`, the API method and probe op
  `kick_everyone`, and the error `kick_everyone_privilege_required` ("This
  Device may not kick everyone."). The kick error reads "This Device may not
  kick Devices." `session-moderation-smoke.py` is now `session-kick-smoke.py`.
- Unchanged so saved Session policies still verify: the signed privilege
  constant `end_session` (mapped like `owner` and `stream_publish`; rejected as
  a Device-API name), the `ended` request kind and membership state. The saved
  Device settings key `moderator_requests` is also kept.
- Behaviour is unchanged. EUnit passes; the OpenSound web app sends the new
  method and privilege name.

## Kept promises: one rule for when a promise lapses — 2026-11-28

- PLAN 4b's reachability, as one rule for every promise others act on
  (TERMINOLOGY "Kept promises"). A Device that depends on another's promise
  and finds it not kept observes `kept:<promise topic>`, addressed to the
  author and naming the promise's revision. Only the part of the author that
  keeps that promise answers: still keeping it, it promises again
  (`ba_session_gossip:renew/2`, the same value with a new revision, as SWIM
  refutes a suspicion); otherwise it promises otherwise. Unanswered for 45 s
  (the earliest that distributed Erlang's default `net_ticktime` declares a
  silent node down), the promise has lapsed (`ba_session_gossip:lapsed/2`):
  every Device stops acting on it; nobody deletes it, and the author's next
  revision revives it.
- Applied to publications. A subscriber observes "not kept" when opening the
  stream times out (10 s) or the running stream's worker fails without the
  publisher closing it, and "kept" when the stream opens. The publisher's
  audio receiver answers: a source still registered is promised again, one
  that is not is promised off air. A lapsed publication loses its offer on
  every Device that sees it lapse: streams close and retries stop, while the
  listener's subscription stays and reopens on the next promise. The
  receiver keeps each source's newest publication, so offers follow from the
  publication and the rule.
- Fixed in passing: the receiver crashed on `audio_link_down` (it read a
  `catalogs` key it no longer has).
- Checked by unit tests (rule, topics, renewal, delivery to the keeper, the
  publisher's answer, offers removed and back). Not yet checked with a real
  publisher killed during a stream, nor how fast the native worker fails when
  audio stops arriving.

## Consistency at rejoin and non-blocking reads — 2026-11-28

- A policy change is no longer lost after a rejoin. Each signed statement
  names the statement it was built on (`parent`, a hash; older statements have
  none). A grant holder remembers its own changes with the statements adopted
  since that build on them (`follow/3`). When it adopts a statement that does
  not build on its change (a concurrent statement won, typically one signed
  by a Device that had just rejoined with an older policy), it applies the
  change again on top (`reapply/1`), once, and only while it holds `grant`.
  A deliberate undo builds on the change, so it is respected. User changes go
  through `change/3`, which carries exactly the fields it sets, so a reapplied
  rename does not overwrite another holder's Response time.
- A request is executed only by the Session runtime it reached: one signed
  before this runtime started (an `ended` that removed this Device before it
  rejoined) is kept and passed on but not executed again.
- A peer's capability or inspection read no longer blocks
  `ba_session_control`: a worker in the Session scope fetches the value (which
  may wait for consent with Ask, or for the Device handler) and the control
  process only signs and sends the reply.

## Gossip goes quiet after a restart; off air at an orderly end — 2026-11-28

- A Device's own records that come back from a neighbour are now kept, by the
  same newest-revision rule as anyone's, and not acted on again. Before, they
  were thrown away. After a restart the neighbour still held them, so the two
  never held the same records: their digests disagreed every Trickle interval
  (250–500 ms instead of 3 s), for as long as the record lived. For a
  publication promise, which never expires, that was forever. Checked: after
  both Devices in `session-restart-smoke` restart, they hold the same records
  and Trickle grows to 3000 ms and stays there.
- `ba_session_gossip` and `ba_audio_receiver` trap exits. At a Session's
  orderly end (Leave, quit) the supervisor's stop then queues behind work
  already sent to them: the receiver promises each stopped source off air, and
  gossip signs and sends it before stopping. A crash promises nothing; on
  restart the saved settings decide again. Unit tests fail without each change.
- `scripts/run-tests.py` keeps each failed test's output in
  `builds/test-results/TIME/logs/`.

- Direct paths no longer churn. `ba_direct` used to answer any new ICE
  credentials from a neighbour by replacing its own agent, which the neighbour
  then saw as new credentials too, and an old setup (a 60 s request record)
  could start that. One side then sent into the other's closed agent: in
  `session-membership-smoke` the creator's End was lost that way (creator held
  `y`'s previous credentials while `y` ran a new agent), and the creator,
  stopping, could not repair it. Now each side's setup is a `path` promise to
  the neighbour, so gossip keeps only the newest, and it follows ICE offer and
  answer: the smaller Device ID offers; the other side follows the newest offer
  and its answer names the agent it answers; the offerer restarts only when an
  answer to its current agent brings new credentials. A neighbour whose
  datagram-sized gossip arrives through Reception is not using its path, so
  this side stops sending into its own until a datagram arrives on it. The
  `path` Session request kind is gone.
- A stopping Device's last words go through Reception too: at an orderly stop
  (End, Leave, quit) `ba_session_gossip` repeats its own records of the last
  5 s through Reception, because it cannot repair later a datagram lost on a
  direct path in one direction. `session-membership-smoke` then passed 30 of
  30 (before: about one failure in 3 to 10 runs).
- `ba_direct` sends on a path only while ex_ice reports its agent connected.
  ex_ice silently drops data in any other state; marking a path connected
  because a datagram arrived (2026-11-27) made one-way black holes. This lost
  a removal in `session-moderation-smoke`.
- A path's answer no longer depends on its agent still gathering: the
  controlled side can connect before its own gathering completes, and its
  answer was then never promised. `session-control-smoke` failed 2 of 3 at
  "direct path received" after the change above; 8 of 8 passed after this one.
- A peer's capability read waits up to 1 s for the Device handler (was 100 ms),
  so ordinary load no longer turns it into "unavailable".

Not fixed: a privilege change can be lost after a rejoin (PLAN Known issues).
EUnit: 201 tests, 0 failures.

## Tests match the current architecture — 2026-11-28

Stale tests were rewritten or removed so each one checks behaviour that exists:

- `cli-session-smoke.py`: the CLI keeps user settings like an app does, so the
  test Devices get Inspect consent from their own `settings.config`
  (`automation` choices) rather than by an API call. Device names are matched
  in the current label form, and the monitor is matched as an Inspector.
  Diagnostics checks only the flags the monitor still gets: `clock.state` and
  `mixer.*` came from the retired Erlang mixer.
- `session-membership-smoke.py`: a removed Device's Session runtime stops, so
  the test waits for `session_status` to be idle instead of reading the control
  snapshot.
- `ba_audio_catalog_events_tests.erl` (did not compile) is replaced by
  `ba_audio_publication_tests.erl`: publications are promises, the newest one
  wins, a late older promise does not bring an offer back, and the Device's own
  source is promised on start, pause and end. The old subscription-replacement
  test is gone; stream setup moves to gossip (PLAN 4b) and gets its test then.
- `web-session-rejoin-smoke.py` no longer tests a retired tab migration that the
  source no longer has.
- Admin, Owner and kick wording became grant holder, creator and removal.
- `tests/README.md` and `tests/control/README.md` now describe the tests that
  exist. They had described AAC, GStreamer, WebRTC/Opus and Manager jobs.
- `tests/UI` (Swift) is removed. It tested the retired Swift chat model
  (`ChatRuntime`, `ChatSnapshot`) and made a core test depend on product
  sources. OpenSoundKit's own `RuntimeJSONChannelTests` covers the reader.
- OpenSoundKit `testAirButtonsReachTheSessionPage` reads the buttons' current
  `data-look` and `data-muted` state instead of retired attributes.
- DeviceWeb `socket_bridge` writes its fake running record as a running Device
  does, with the socket path as a JSON string.
- `scripts/run-tests.py` no longer picks up agent worktree copies under `.claude/`
  or `_build` output.

Then the code only tests used was removed:

- `status.read`, its replies and `read_status`: a Device's state reaches the
  others as gossip. New Sessions no longer grant `status_read`. The name still
  parses, because policies saved before this list it, and it grants nothing.
- The Erlang Mixer's diagnostics (`mixer.*`, `output.*`, `mix gain`) and their
  CLI monitor lines. Nothing supplied a `mixer` map any more; the native engine
  reports its counters as `transport.*`. `audio_observation` stays: it carries
  clock, receiver, transport, levels and failure trace.
- OpenSound's `audio-diagnostics.mjs`, which only its own test imported.
- A bug this hid: `wait --until audio-flowing` could never succeed with the
  speaker on, because speaker progress read the retired mixer. It now counts
  packets the native speaker received for playing subscriptions.

EUnit: 194 tests, 0 failures, with no files set aside.

## Lighter gossip messages and records — 2026-11-28

- Gossip messages (digest, summary, records) no longer travel inside the
  Session-control frame. Each is a CBOR map sealed with COSE_Encrypt0 under
  the Session's envelope key and its own AAD (`beamaudio-gossip/v1:`): the
  seal shows a Session member sent it, records prove their authors, and
  repeating one changes nothing, so the relaying Device's identity, join
  certificate, link, sequence and signature are gone. Through Reception they
  travel as `session_gossip` (base64); direct-path datagrams go to gossip
  first, which hands Session-control packets on. The `digest`, `summary`,
  `records`, `board` and `policy` control kinds are removed.
- Records no longer carry the Session ID (bound as COSE external AAD) or a
  version field (in the signing context `beamaudio-gossip-record/v4:`).
- Messages are packed by size into one datagram (about 1.1 kB). Sealed
  sizes: digest 448 → 93 bytes; one record message 790 → 407; three records
  or 24 summary entries per datagram.
- Without gossip on control links, meeting a Device is now also its first
  gossip, and the Device list shows a Device connected while a control link
  or a direct path is up or its gossip came in the last 10 s (until
  reachability, PLAN 4b).
- **Validated:** core EUnit 192 tests, 0 failures; `session-control-smoke.py`
  over the public Reception; local-Reception smoke tests 9 of 11, the same
  two pre-existing failures.
- **Found and fixed the same day:** (1) ex_ice sometimes carries data while
  never reporting "connected", so paths stayed "checking" and gossip went
  through Reception; a datagram on a checking path now marks it connected
  (RFC 8445 allows data on any valid pair). (2) Summaries were answered
  with summaries, which looped at network speed whenever a record could
  not be taken (about 120 datagrams a second seen with an Inspector);
  a summary is now never answered with a summary: Trickle restarts and the
  next digest brings the other side's summary. (3) A summary in several
  parts made the receiver send every record missing from one part; each
  part now names the key range it covers. Afterwards about 0.4 datagrams a
  second per neighbour in steady state; the snapshot shows `direct` paths.

## Chat, request board and policy as gossip — 2026-11-28

- Chat lines are `chat:<id>` records (one hour), so a Device that joins
  later gets the last hour from a neighbour; lines from Devices this one
  excluded are not shown. The `chat.message` control operation and its
  Session-control path are removed.
- Request board entries are `board:<id>` records written by the entry's
  author (a day, as the board keeps them); the encounter-time board send
  and the forwarding of new entries are gone.
- Each Device promises the newest signed policy statement it holds
  (`policy`, never expiring), so any holder can hand it on, also after the
  signer is gone or everyone restarted; membership merges it exactly as
  before. The `tell` on encounter and the `behind` re-share in
  `ba_session_control` are gone. Records may now be up to 20 kB (a
  statement can be 16 kB); records over one datagram go through Reception.
- **Validated:** core EUnit 193 tests, 0 failures; `session-control-smoke.py`
  over the public Reception; local-Reception smoke tests 9 of 11 (the same
  two pre-existing failures, at the same lines). Left as messages: stream
  setup and the Inspector's reads.

## Requests between Devices as gossip records — 2026-11-28

- Every request one Device makes of another (playback step and result,
  privilege release, rename, Response time request, remove, End) is now a
  gossip record `request:<id>` addressed to that Device: its subject travels
  in the record, it lives 60 s, and only the addressed Device acts on it,
  through `ba_device_request:deliver/3` (the author's rights from the
  installed policy, the same age rules, then the same executor).
  `ba_session_control:session_request/2` and `send_session_request/2` route
  request kinds there, so no caller changed. Playback no longer requires a
  control link to the requester.
- A Device's new own record is pushed once to its neighbours at once; the
  digest exchange then finds them in agreement. End is signed and handed to
  Session control before the ending Device's own Session stops
  (`ba_session_gossip:request_now/2`).
- Fixed: a neighbour that restarted sent new ICE credentials, but the old
  agent stayed "connected", so gossip went into a dead path and never fell
  back to Reception; new credentials now replace the path.
- Still messages: chat lines, the request board, policy statements, stream
  setup, and the gossip exchange and path setup themselves.
- **Validated:** core EUnit 193 tests, 0 failures; `session-control-smoke.py`
  over the public Reception; local-Reception smoke tests 9 of 11 (End,
  kicks, privileges, moderation, crash chat, reconnect, restart, parallel
  Sessions, CLI memory, names); the two failures, `session-membership-smoke.py`
  and `cli-session-smoke.py`, predate this work.

## Compact COSE framing: gossip fits one datagram — 2026-11-28

- Session-control packets are COSE_Sign1 (RFC 9052, Ed25519) over CBOR
  (RFC 8949) bodies, and the end-to-end envelope is COSE_Encrypt0
  (ChaCha20/Poly1305) bound to the Session (`ba_cose`, using the `cbor` 1.0.2
  library, MIT). Gossip records are COSE_Sign1 too and no longer carry their
  subject (the topic says whose it is). IDs stay hex in the code and travel as
  raw bytes. Reception frames are text, so packets through Reception are
  base64; direct paths carry raw bytes. Invitation links and policy
  statements keep their stored JSON format. Protocol version 4; every Device
  must be updated together.
- Sealed sizes: digest 1 240 → 448 bytes; one record message 2 752 → 790;
  about 43 bytes per summary entry. Gossip sends one record or 16 summary
  entries per message; `ba_direct` refuses packets over 1 200 bytes, which
  then go through Reception instead of fragmenting.
- **Validated:** core EUnit 192 tests, 0 failures (new `ba_cose_tests`);
  `session-control-smoke.py` 4 of 4 over the public Reception (with the
  probe's forged packets sent base64); local-Reception smoke tests 9 of 11,
  the same two pre-existing failures. **Not validated:** Devices on different
  networks; how often real records exceed one datagram (not counted yet).

## Reception dependency advisories — 2026-11-28

- ReceptionDesk now pins `phoenix 1.8.17` and Hex `cowlib ~> 2.22` (locked
  2.22.0, which includes the CVE-2026-43966 fix, so the upstream git pin is
  gone); the lock moves `cowboy` 2.20.0→2.21.0, `plug` 1.20.3→1.20.4, `ranch`
  2.3.0→2.4.0, `telemetry` 1.4.3 and `websock_adapter` 0.7.2. `mix hex.audit`
  is clean.
- Exposure: Reception uses no Phoenix Channels, sockets or Presence (raw
  `WebSockAdapter` in `Plug.Router`) and no `Plug.Parsers`, so the two Phoenix
  advisories (EEF-CVE-2026-129344, -128361) and the Plug multipart one
  (EEF-CVE-2026-120287) were not reachable. The Cowboy one (EEF-CVE-2026-115701,
  unbounded pipelined HTTP/1.1 buffering while a handler runs) applied to the
  public endpoint, limited by Reception's short-lived HTTP handlers.
- **Validated:** `mix test` 4 of 4; `MIX_ENV=prod mix compile
  --warnings-as-errors`; local-Reception smoke tests 9 of 11, the same two
  pre-existing failures (`session-membership-smoke.py`, `cli-session-smoke.py`).
  **Not validated:** the Docker image and the deployed beamaudio.onrender.com,
  which still runs the old dependencies until the owner redeploys. Device Web
  (`cowboy 2.20.0`, loopback only) and `src/control` (git-pinned Cowlib) were
  not changed.

## Direct gossip paths between Devices — 2026-11-28

- `ba_direct` (one per Session scope) keeps one ICE agent (ex_ice 0.16.1,
  pure BEAM) per gossip neighbour and carries the gossip exchange as plain
  datagrams; the audio engine is not involved. Reception carries only each
  side's ICE credentials and candidates (a `path` Session request); the
  Device with the smaller ID controls the checks. A datagram is the same
  sealed Session-control packet as one through Reception and passes the same
  authentication. `ba_session_control` sends digest, summary and records on
  the path when it is connected and through Reception otherwise; other
  kinds stay on Reception until they become gossip (PLAN 4c step 3).
- Packets now take two routes, so the control protocol's replay check is an
  anti-replay window (RFC 4303 3.4.3, 64 sequences): each sequence once,
  out of order within the window. Before this, a request overtaken by a
  direct gossip packet was dropped as a replay (seen as an intermittent
  `request_timeout` in `session-control-smoke.py`).
- Build: rebar3 builds ex_ice and its dependencies through rebar_mix;
  `scripts/place-elixir-runtime.py` places Elixir's `elixir` and `logger`
  beside the core; `ba_core` lists `ex_ice`, so the relx release (Mac app)
  includes all of them; the iOS runtime copies them. Elixir's logger adds
  primary filters that dropped the supervisor reports crash notices come
  from; `ba_app` removes them. Elixir 1.20.5 installed with Homebrew on this
  Mac.
- **Validated:** core EUnit 188 tests, 0 failures (new: reordering within
  the window, the path payload through signed control); `rebar3 release`
  contains ex_ice, elixir and logger; `session-control-smoke.py` over the
  public Reception passes 6 of 6 times and now waits until the direct path is
  connected and has carried gossip. **Not validated:** the Mac app, iOS and
  Windows builds; two Devices on different networks (only one Mac, both
  Devices local); TURN.
- **Local-Reception smoke tests on this Mac** (ReceptionDesk dependencies
  fetched and compiled; the fixture now uses the installed erl and Elixir on
  macOS): 9 of 11 pass, among them `device-label-smoke.py` (names by gossip),
  privileges, peer admission, moderation, crash chat, reconnect, restart,
  parallel Sessions and CLI Session memory. `session-membership-smoke.py`
  (a kicked Device's snapshot finds no `ba_session_control`) and
  `cli-session-smoke.py` (Inspect refused by Settings) fail the same way on
  the previous commit, so they predate this work.
- **Reception security:** `mix hex.audit` reports HIGH advisories for the
  pinned `phoenix 1.8.16` (EEF-CVE-2026-129344, EEF-CVE-2026-128361) and
  `cowboy 2.20.0` (EEF-CVE-2026-115701), both used by the deployed Reception.

## One gossip message layer — 2026-11-28

- `ba_session_gossip` is now a process per Session scope that owns every
  record: `{author, subject, topic, value, revision}`, signed by its author
  (a promise when author = subject, otherwise an observation). It keeps the
  newest revision per (author, subject, topic); revisions are the author's
  Session time in ms. Promises (device, playback, publication:<source>,
  levels) never expire; observations (response 160 s, levels_interest 5 s)
  expire by their revision on every Device alike. Promising an unchanged
  value does nothing.
- Spreading is digest anti-entropy timed by Trickle: digests to neighbours
  at most 3 s apart, skipped after two matching ones; a different digest
  restarts the timer and the sides exchange a summary and then only missing
  records (as a map: control messages carry no JSON arrays). The flooded
  `note`, the `current` handover, the seen-ID memory, publication repeats
  every 10 s and their 30 s expiry are gone. Membership only gives the
  process its view (join, neighbours, removed Devices).
- Every producer and consumer uses it: Device facts, playback, publications,
  meters, meter requests, Response time batches. Wire messages `digest`,
  `summary` and `records` replace `note`; every Device must be updated.
- **Open:** a publisher that vanishes without going off air keeps its
  promise until reachability observations exist (PLAN 4b). A record one side
  keeps refusing (e.g. its author is removed only there) is offered again on
  each digest mismatch.
- **Validated:** core EUnit 187 tests, 0 failures (signing and checking,
  lifetimes, removed and forged authors, promise-once, digest, summary and
  record exchange, pending promises, the round trip through signed Session
  control). `session-control-smoke.py` over the public Reception now waits
  until each Device holds the other's promise: passes, with no refused
  messages and the Trickle interval at its 3 s maximum afterwards.

## Response time on the gossip pattern — 2026-11-28

- `ba_response_time` now uses `ba_trickle` and `ba_observations`. Each
  playing Device reports its newest delay batch (`response` note with a
  revision); reports start at 250 ms after playback starts, grow to at most
  3 s apart, are skipped after two similar reports from others in the same
  interval, and stop with the last stream. Each Device counts once with its
  newest batch, weighted by age (20 s half-life), instead of every batch for
  two minutes. Automatic adjustment is checked on each change instead of on
  its own schedule, and each new value is requested once. `ba_cadence` and
  the 250 ms tick are gone. The `response` note now carries `revision`;
  every Device must be updated together.
- **Validated:** core EUnit 182 tests, 0 failures (Response time tests
  rewritten for newest-per-Device, age weighting, once-per-value requests,
  Trickle start, suppression and stop). **Not validated:** on real Devices.

## Gossip building blocks — 2026-11-28

- `ba_trickle` (RFC 6206): one send point at random in the second half of
  each interval, skipped after hearing k consistent messages; intervals
  double up to Imax; an inconsistency restarts from Imin; after a long wait
  the next interval starts now, so missed intervals send nothing.
- `ba_observations`: one entry per author (its newest revision), batches as
  {Count, Sum}, numbers and yes/no answers as single samples, weights
  2^(-age / half-life), bounded to the most recent authors, pruned below a
  weight floor. Two half-lives give a trend.
- Both are pure modules with no process, not used by gossip yet (PLAN 4b).
  12 EUnit tests; core EUnit 183 tests, 0 failures. The cleanup of
  `ba_audio_restore_events_tests` no longer races a killed stand-in's name
  (it failed once in four runs).

## Device facts by gossip — 2026-11-28

- A Device no longer asks each new peer for its details when they connect.
  Its own facts (name, playback-control offer, whether its audio has an
  error) come from `ba_device_handler` and travel in a signed `device` gossip
  note (`ba_session_gossip`), signed and sent once by membership when they
  change; unchanged facts send nothing. Each newly encountered Device gets
  the current note directly as `current`, whatever its age, and does not
  pass it on. Nothing is re-sent on a timer. Receivers keep the newest revision per Device
  (`device_facts` in the membership status), remember the name in Session
  memory, and the Device list reads from there. Removed: the connect-time
  capability read in `ba_session_control` and its `peer_names`,
  `peer_errors` and `peer_playback` caches.
- **Validated:** core EUnit 171 tests, 0 failures, including the note's
  validation, newest-revision handling, announce-only-on-change and the
  unforwarded handover;
  the core compiles with warnings as errors.
- **Full catalog on this Mac** (`OpenSound/scripts/test-all.sh`): 14 passed,
  among them `session-control-smoke.py` over the public Reception, the engine
  sync test and the Web app tests. 14 failed, none from this work: 11
  Reception smoke tests stop at "Compile the Phoenix service first" (no
  Elixir here); core EUnit stops at the broken
  `ba_audio_catalog_events_tests.erl` (171 pass without it); DeviceWeb EUnit
  `socket_bridge` fails the same on the previous commit; the two Swift
  packages fail in code untouched here (`tests/UI` no longer compiles against
  `ChatRuntime`; OpenSoundKit's mic default test). 7 could not run (Windows
  only, no `mix`, no Chrome path). Real Devices must show peer names, the
  playback controls and error marks within a moment of connecting.

## Cleanup pass; resample once at the player — 2026-11-28

- **One request route.** Every authorized Session request reaches its executor
  through `ba_device_request:execute/3`; the per-kind rules (rights, maximum
  age, executor) sit together in `ba_device_request`. The playback-only
  routing branch in `ba_session_control` and the playback-only freshness check
  in the protocol are gone (a playback step still must be under 30 s old).
- **Leftovers removed.** `ba_stream_handler` and its one implementation
  (callbacks from the Erlang media path), `ba_no_capture` and the
  `audio_capture_adapter` setting: every Device uses `ba_audio_capture`, which
  reports what its platform cannot send. Stream descriptors are FLAC-only
  (`sample_rate`, `channel_count`, `clock`); offers no longer carry `format`.
- **No `manager` in the signed policy.** Policy statements are v3 without the
  field. Saved v2 statements no longer validate: such a Device restarts from
  the invitation's revision 0 (the creator holds every privilege), so grants
  made in existing Sessions must be given again.
- **Response time.** Automatic changes happen only while some Device reports
  playing and at least two fresh measurement batches exist. A Device whose
  addresses change, or whose audio connection returns after a change, discards
  its timing window and ignores batches for 10 s.
- **Resample once (engine and stream setup).** The sender keeps the capture
  device's rate (standard FLAC rates 8–192 kHz) and no longer resamples. It
  follows its device clock as a line on the Session timeline and sends RTCP
  sender reports over SRTCP (every 250 ms, at once after a route or timeline
  change). Speakers place stream positions from those reports and resample
  once to their output. `signal.stream` carries `position` instead of
  `anchor_ns`; the profile is `engine_flac_srtp_v3`. Packets stay 192 frames
  (larger lossless blocks would exceed a safe datagram size).
- **Validated on this Mac:** core EUnit 169 tests, 0 failures (with the broken
  `ba_audio_catalog_events_tests.erl` set aside); the engine builds without
  warnings; `tests/macOS/audio-engine-sync.escript` passes (tone, two
  receivers over local ICE: worst mean 21 µs during start-up, about 5 µs
  after 12 s, no late, rejected or re-positioned audio; the same as before the
  change), also with 5% loss (all drops recovered); `tests/transport/srtp-rejoin.py`
  passes. **Not validated:** the full Erlang stream setup between Devices,
  iOS and Windows builds, real device clocks with drift (the tone source has
  none), and the network-switch rule on a real handover. Every Device must be
  updated together.

## Windows audio engine shell; page zoom — 2026-11-27

- **Windows audio.** `src/Audio/adapters/Windows/engine_shell.cpp` gives
  Windows the shared engine: WASAPI shared-mode output, the default microphone
  and system audio through process loopback that excludes the engine's own
  process tree. The device rate is kept and WASAPI converts the channel
  layout. Output time comes from `IAudioClock`, capture time from each
  packet's QPC position, and the host clock is QPC. `ba_app_session` gives
  Windows the same capture sources as Mac and iPhone. The engine path is
  `ba_audio_engine.exe` (`ba_audio_engine:program/1`), and CLI audio Devices
  are allowed on Windows. The app ships the engine and PDB beside
  `OpenSound.exe` and sets `BA_AUDIO_ENGINE`.
- **Engine portability (all platforms).** The packet thread now waits on a
  condition variable instead of a pipe and `poll`. Control I/O goes through
  `_read`/`_write` on binary-mode descriptors on Windows. On Windows the crash
  report comes from an unhandled-exception filter and `SIGABRT`, and the iOS
  loopback server is not built. Engine library downloads use the system `curl`
  on every platform, because Python's OpenSSL rejected this PC's certificate
  chain (the same reason `setup.py` uses curl).
- **Discontinuity rule (all platforms).** On Windows, a 17.8 ms hole appeared
  in loopback capture when a receiver opened its output and Windows
  reconfigured its audio engine (packets went from 480 to 512 frames). It was
  under the 20 ms jump limit, so it was slewed at 1000 ppm for about 14 s; an
  output stream showed the same effect at start. Capture and speaker now
  re-position at once when a callback's host time does not continue where the
  previous one ended (more than 5 ms, `GapNs`). Afterwards the sender started
  within 0.3 ms instead of 14 ms, and both receivers stayed within ~0.3 ms from
  the first window.
- **Build.** `scripts/platforms/Windows/build-engine.py` gets the MSVC
  environment, builds the pinned libraries via `prepare-engine-deps.py
  --platform Windows` (Ninja, static CRT) and links `builds/CLI/ba_audio_engine.exe`.
  OpenSound `build.py` and the core `build.sh` (Git Bash) run it.
- **Validated on this PC** (Windows 11, VS 18.8 / MSVC 14.51): the engine
  builds and `tests/macOS/audio-engine-sync.escript` runs (tone sender and two
  receivers over local ICE, SRTP, FLAC, WASAPI). With the tone, receivers
  stayed at 200–335 µs mean scheduling error over 30 s and agreed with each
  other to about 10 µs, with no late or rejected packets. With system audio:
  continuous capture, sender error under 0.35 ms after start-up. The only
  re-positions and the single late packet happened during start-up. The test's
  100 µs pass mark was set on the Mac; Windows' `IAudioClock` readings are
  coarser, so the run reports FAIL on that mark. This is software scheduling,
  not speaker timing. OpenSound for Windows built with the engine. 23 of 25
  selected EUnit tests passed, including new Windows configuration and engine
  path tests. The 2 failures already existed: a test expecting no
  playback-control notice outside macOS, and a test calling the removed
  `ba_device_label:family_type/1`.
- **Not validated:** a real Session with the iPhone (owner test next), the
  microphone on hardware, default-device changes (output stays on the device
  it opened), and Mac/iPhone rebuilds with the shared engine changes. There
  is no wire or profile change; mixed builds interoperate.
- **Page zoom (all hosts).** The browser and WebKit no longer zoom the document:
  the viewport meta sets `maximum-scale=1, user-scalable=no`, every element has
  `touch-action: pan-x pan-y`, and WebKit gesture events are cancelled. Pinch,
  Ctrl/⌘ + wheel (one ×1.1 step per mouse notch; trackpad pinches follow the
  fingers) and Ctrl/⌘ + plus/minus/0 scale only the page sections inside
  `main` (CSS `zoom`, 0.5–3×, remembered in local storage). The top controls,
  playback dock, bottom row and dialogs keep their size. Double tap does not
  zoom. 41 frontend tests and the Chromium UI harness pass. A headless Edge
  check with real input events confirmed that Ctrl+wheel, Ctrl+0, a two-finger
  pinch and a double tap leave the browser scale at 1 and the bottom row at the
  window edge, with ON AIR unchanged. iPhone, Mac app and Windows app still need
  the owner's check.

## Experimental playback requests

- Device menus offer Previous and Next for a visible system-audio broadcaster.
  The requests are signed and addressed to that Device. Playback control
  settings are Always, Ask and No, with Ask as the default. An approval
  consumes one request. The broadcaster checks its current publication and
  Session rights again before acting.
- The macOS adapter targets Music when it is actively playing a finite track on
  the captured output. The requester sees the result and available track title
  in Chat. Other players and platforms currently have no adapter.
- Core and DeviceWeb compilation, macOS syntax checks, AppleScript compilation,
  40 isolated Erlang tests and 31 frontend tests passed. A pre-existing
  catalogue test syntax error blocks the normal EUnit runner. Live Music,
  macOS Automation permission and two-Device use still need validation.

## Monitor mix gain

- The terminal monitor shows the native mixer’s actual gain on each receiving
  Device. Two contributing inputs give −6.0 dB and one gives 0.0 dB. The gain
  is exposed through Inspect when the speaker measurement is fresh.
- Core compilation, native syntax checks and 17 isolated diagnostics and
  monitor tests passed. The normal EUnit command hit an unrelated syntax
  error in the catalogue test after the merge. Live display needs rebuilt
  receiving Devices and monitor.

## Faster reconnection after a network change

- An authenticated replacement request on the same Subscription, source and
  current Contract now retires the old sender attempt immediately. A late
  close for that attempt cannot stop its replacement.
- When Reception reconnects, receivers waiting after an unavailable signaling
  send retry on the next audio tick. The retry still checks the live link,
  Contract and clock.
- 41 targeted Erlang tests passed. The audible handoff time still needs to be
  measured on rebuilt Devices.

## iPhone Wi-Fi-off handoff — 2026-11-21

- The owner heard audio resume after about 15 seconds on Paavo's iPhone (2).
  The handset’s log shows interface changes starting at 16:44:08 Helsinki
  time and failed ICE setup sends at 16:44:15 and 16:44:26.
- The sender rejected a replacement subscribe at 16:44:27 while it still held
  the old provider attempt. That attempt ended at 16:44:33 when ICE failed.
  The handset connected via NAT at 16:44:39, about 12 seconds after the
  rejected subscribe and 31 seconds after the first interface change.
  The logs time media connectivity and the owner timed audible recovery.

## Monitor failure history

- The terminal monitor shows cumulative failure counters and the last event's
  age as muted history. Current channel errors still appear as alerts, and
  missing diagnostics are marked unavailable.
- All 10 monitor tests passed. The owner is testing Wi-Fi reconnect on the XR.

## Response time choices and shared cadence

- OpenSound Settings offers Automatic with the current delay, 250 ms and 2 s.
  Fixed choices are signed Session settings. Automatic restarts from the
  current delay. A fixed setting ignores adjustments already in flight.
- Delay reporting and automatic checks use the same observation-based cadence
  helper. Their intervals, observation counts and reset events remain local
  to each loop.
- 62 targeted Erlang tests and 28 frontend state tests passed, including
  fixed-mode persistence on rejoin and re-enabling Automatic. Apps and live
  multi-Device playback still need verification on matching builds.

## Automatic Response time from Session gossip — 2026-11-21

- Every Device publishing an unpaused input now requests a Response time of
  2.5 times the fresh, sample-weighted Session delay mean, increasing or
  decreasing the shared setting. It rounds once to integer milliseconds and
  keeps the existing 3000 ms limit (45 ms becomes 113 ms).
- Checks start at 500 ms and grow through 1, 2, 4 and 5 seconds. New inputs and
  playback starts reset the cadence; pausing/stopping all inputs or losing the
  local audio controller stops changes. Missing measurements retain the setting.
- Microphone-only publishers may request measured adjustments without on_air.
  Grant holders sign changes through the existing Session request path.
  Duplicate settings do not create signed revisions.
- Core compilation with warnings as errors and 23 focused EUnit tests passed,
  covering adjustment in both directions, rounding/limits, cadence/reset,
  readiness/freshness, controller loss, duplicate settings and request rights.
  Whitespace checks passed. No app rebuild, deployment, live Session or physical
  playback validation.

## Source publication gossip and speaker mixing — 2026-11-21

- Microphone and system capture use the same signed publication format.
  Listeners receive the descriptor by gossip and use addressed messages for
  subscription setup. Withdrawal revisions supersede older announcements.
- The native speaker mixer divides the summed signal by the number of enabled
  inputs that rendered a contribution. The speaker meter sees the result.
- 71 targeted Erlang tests passed. A Linux native integration test routed
  synthetic microphone and system signals through FLAC/SRTP using in-memory
  transport. The mixed peak was -1.94 dBFS, the remaining source after mute
  was -0.92 dBFS, and both muted read -96 dBFS. Physical devices and live ICE
  remain unverified.

## On-demand level gossip — 2026-11-21

- The metrics monitor and audio state changes send a signed level-interest
  note. Each Device with Session-wide Inspect consent gossips its fresh
  measurements at most once per note. Remote meters reach the monitor from
  gossip; the cache preserves the last observation of each signal.
- 69 targeted Erlang tests passed, including duplicate interest delivery,
  signed level validation and out-of-order measurements. Live multi-Device
  gossip is unverified.

## Native Device levels — 2026-11-21

- The native engine meters microphone input, the encoded system-audio source
  and the final speaker mix. One OTP observer reads the three named meters
  over the existing engine connection. The Device snapshot and consented
  Inspect capabilities use that cache, with one row per signal.
- The native engine built on Linux. A synthetic device test with in-memory
  media transport checked nonzero microphone, encoded capture and mixed speaker
  levels and verified that all three reached one Erlang gossip publication.
  The engine omitted inactive meters after stopping. Physical Apple devices
  and live ICE remain unverified.

## Playback and Response time gossip — 2026-11-21

- The native engine measures packet timing locally during playback. Signed
  `response` notes carry the sample count and exact sum. Receivers count each
  note once and calculate a sample-weighted Session average.
- A new Subscription resets the reporting cadence. With samples available,
  the target interval grows from 250 ms to at most two seconds. Playback
  starts, stops and failures update the Device snapshot via signed notes.
- The 32 targeted Erlang tests passed. The changed C++ files passed a Linux
  syntax check with an Apple socket constant supplied for compilation.
  Apple builds, live playback, and OpenSound UI presentation are unverified.

## Clock, media profile and DeviceWeb lifecycle — 2026-11-21

- Session clock resync cancels the pending read or uses the in-flight query.
  A regression test checks that repeated resyncs and stale timer messages
  leave one scheduled read.
- Stream offers advertise `engine_flac_srtp_v2`, which requires the
  `packet_index` already carried in stream setup. Both endpoints need the
  new profile for Session audio.
- DeviceWeb publishes its current origin without calling the application
  controller during shutdown. The listener lifecycle test can now check
  stop and restart. The monitor fixture uses the current Inspect consent.
- Linux with OTP 27: core compiled, 149 of 151 core tests and six of seven
  DeviceWeb tests passed. The other three tests require Unix sockets that
  returned `eperm` in the test environment. The OpenSound web build and all
  37 frontend unit tests passed. Native apps and physical audio were outside
  this run.

## Mac Web restart default — 2026-11-20

- The Mac Web launcher now stops its existing named Web Device before starting
  it with current code/assets, preserving saved identity, settings and remembered
  Sessions. It uses the existing instance-checked CLI stop; native Mac/iPhone
  apps are unaffected. Stale records still require verification and cleanup.
- The reported failure was a stale `OpenSound/running.json`: its Unix socket
  was absent and no process matched that Device's boot directory. Removed only
  that verified record, then started the same saved Web Device successfully.
  The local Web endpoint returned HTTP 200 and was opened in the browser.
- Shell syntax and whitespace checks pass. No native app rebuild or deployment.

## Focused cleanup pass — 2026-11-20

- Consolidated synchronous Session reads into one send/error/caller-bookkeeping
  helper, replacing duplicated status, capability and inspection handling.
- Local and remote private capability reads now use the same `ba_inspection`
  approval entry point. Log validation owns the single chunk-size definition;
  the Device API and CLI reuse it, and its base64 limit is derived from it.
  Removed the redundant Inspect policy-key parsing branch.
- Frontend Calibration grouping is declared once and reused for displaying
  choices, pending revocations and preview edits. No UI layout, consent policy,
  native media, timing or buffering behavior changed.
- Validation: 46 targeted core EUnit tests and 28 frontend state tests pass;
  denied/pending/declined private capability reads are checked alongside log
  consent. Core compilation uses warnings as errors; both diffs pass whitespace
  checks. No app rebuild, deployment, live-session control or visual review.

## Mobile playback recovery and Inspect — 2026-11-20, end of session

This section supersedes the earlier mobile-data and inspection status below.

- **ICE recovery:** a failed native media attempt now ends its OTP worker, so
  a new attempt can replace it instead of being rejected as an old attempt.
  After the owner's rebuild, logs show a connection through the carrier NAT.
- **SRTP rejoin:** that connection received packets but rejected authentication.
  Switching Mac ON AIR off/on restored audible playback on mobile data. A native
  regression reproduces the cause: a fresh receiver lacks the sender's SRTP
  rollover counter after the 16-bit RTP sequence wraps (about 262 seconds at
  250 packets/s). Signed stream setup now carries the native sender's 48-bit
  packet index; the receiver seeds libsrtp before its first authenticated packet.
  Established replay protection remains intact. This latest fix is implemented
  and compiled, **not yet rebuilt/deployed into the apps or verified on phones**.
- **Listening report:** after the ON AIR restart the owner heard both iPhones
  playing in perfect sync at 800 ms Response time. This is listening acceptance,
  not a physical timing measurement. No TURN service was needed for this test.
- **Inspect:** Settings now includes a separate Inspect choice. Friendly
  approves Calibration, Speaker, Inspect, Location and Processing, and asks for
  Microphone. Strict asks for Calibration and Speaker, and refuses Microphone,
  Inspect, Location and Processing. Inspect defaults on outside Strict when
  migrating settings without that choice; saved Ask/No survive restart.
  Private metrics and bounded runtime-log reads use the existing signed Session
  request/approval path. No/Ask refusal and approval were exercised. After the
  owner chose Approve for me, the CLI downloaded a 315,148-byte iPhone runtime
  log through Session control, without USB file-copy tooling.
- **Checks:** 44 targeted core tests passed for inspection/consent/protocol/audio
  recovery, followed by 32 receiver/protocol tests after the stream schema change
  and 14 receiver/config tests after boundary and persistence assertions. The
  frontend's 28 state tests pass. The native SRTP regression covers late joins
  across multiple wraps, wrap boundaries, a corrupted first packet and replay
  rejection. Changed capture/speaker/engine C++ files compile for macOS. These
  are focused checks, not full app builds, iOS compilation or deployment.
- **Deferred:** opening Chat disturbs playback on Wi-Fi too; the owner also
  reported a 5–10-second HTML-layer freeze. The cause is not established.
  Output callback-gap and packet-queue-delay counters were proposed but **not
  implemented**, following the owner's request to wrap up and test first.
  Leave UI, clock and buffering changes for the next investigation.
- **Handoff:** stopped the temporary Inspector Device and its foreground monitor;
  the owner's Mac and iPhones were left running. Changes are ready for the
  owner's rebuild and manual testing; no further deployment was performed here.

## Approval Settings and internet playback investigation — 2026-11-20

- Settings now has **Approve for me**, followed by Calibration (microphone and
  speaker together), Speaker, Microphone, Location and Processing, each with
  Always / Ask / No. Approval actions say Approve. Calibration writes both
  existing calibration permissions in one configuration edit; different saved
  choices remain untouched until the user selects a combined choice. Processing
  uses the existing `dsp` permission. No new processing engine was added.
- Validation: 27 frontend state tests and 3 targeted core tests (Device consent
  and ICE configuration) pass; frontend syntax checks pass using Node 22.
  The default Homebrew Node cannot start because its simdjson library is missing.
  Native apps were not rebuilt, restarted or installed; no visual review.
- Internet playback is still unresolved. A temporary, audio-disabled CLI
  Inspector read the owner's current Session: one iPhone had a direct path;
  the other had Playback consent and an active subscription but failed ICE.
  The Inspector was stopped afterward; the owner's Devices were not changed.
  Existing Mac logs confirm that the earlier route code learned a carrier
  endpoint from receiver punches. These records alone do not prove received
  audio or establish the NAT's mapping/filtering behavior.
- Removed Erlang's STUN/TURN hostname pre-resolution, which discarded all but
  the first address. libjuice 1.7.4 already resolves names on its own resolver
  thread and checks multiple STUN addresses. The regression test verifies that
  configured names survive even without a DNS answer in the calling process.
  This fixes address truncation; it is not a confirmed fix for mobile playback.
- The earlier conclusion below that a relay is necessary is superseded by the
  owner's correction. Next: load the change into the apps, capture detailed
  ICE checks on both ends with `BA_ICE_DEBUG`, and compare Wi-Fi/mobile data
  with USB unplugged. IPv4/IPv6 translation remains a hypothesis. The shared
  chat log and CLI currently expose ICE failure, not detailed candidate checks.
  TURN remains deferred; no relay account or deployment was created.

## Session time is UTC; measured Response time — 2026-11-20

- **Clock (simplification pass 4).** Every Device reads UTC itself: system clock
  at once, then a burst of four SNTP queries once a minute (shortest round trip
  wins). Master/follower sampling, handover, the filter, `time.message`,
  `time_read`/`offset_write` and the test-only clock API are removed. Clock
  folder went from ~800 to ~235 lines. Measured from this Mac: readings agree
  within ±0.5 ms; slow replies were off by up to 8 ms.
- **Response time setting** is in the signed Session statement (`response_ms`),
  changed like the Session name. Automatic and the mixer-era lateness advice are
  removed.
- **Measured Response time.** The engine measures per packet the Response time it
  needed (op `response`: mean, p85, p99, max); Devices gossip their p99 (2 s after
  a stream starts, doubling to once a minute). Monitor and Settings show the
  average in place of the Automatic button.
- **iPhone shell** refreshes output and input latency on audio route changes
  (speaker ↔ Bluetooth), so playback stays on Session time.
- **Layout.** `src/Audio/src` is now `src/Audio/control/` with `engine/`,
  `streams/`, `sources/`, `diagnostics/`.
- **iPhone silent after launch (fixed, not yet re-tested).** The first
  `start_speaker` after app launch activates the iOS audio session and took over
  5 s; Erlang gave up, the speaker was created anyway, and every retry was
  refused ("speaker already started"). Now a new start for the same SSRC
  replaces the old speaker, the start waits up to 15 s, and route-change
  notifications are handled on their own queue.
- **Mobile data** still fails (ICE failed): symmetric carrier NAT, no TURN relay
  configured yet. Next: owner creates a Cloudflare TURN key; Devices fetch
  short-lived credentials.
- Stale exports removed (dead arities and functions only the old clock used).
- Validation: 144 EUnit tests and 35 WebApp tests pass; macOS engine builds and
  the changed engine files compile for iOS. Not yet run on real Devices; the
  Reception-based smoke tests were not run (Reception not compiled). Old builds
  cannot join Sessions with new ones (statement and permission changes).

## Connectivity on libjuice (ICE) — 2026-11-20

- Our probes, punching and STUN code were replaced by libjuice 1.7.4 (pinned,
  checksummed; built for macOS and iOS): ICE candidates, checks, path choice,
  STUN and TURN. Engine: `ice.*` (connections named by Erlang, events, an
  inbound queue so the packet thread stays the only owner of stream state),
  `recovery.*` (NACK and resend, moved out of speaker/capture), `net.*` now only
  packet formats. Erlang: `ba_audio_route` (STUN/TURN config with names
  resolved in Erlang, interface checks); setup messages carry ICE
  descriptions; the iPhone's path notification triggers an immediate check.
- Found on the way: libjuice logs to standard output by default, which is the
  engine's protocol channel (one warning corrupted it); its log now goes to
  stderr (`BA_ICE_DEBUG=1` for debug level). The term decoder now accepts
  small-integer lists (the external format packs them as strings).
- Checked: measurement over ICE with 3% loss passes (all 73/73 recovered);
  two CLI Devices in a real Session, system audio and microphone at once,
  "ICE connected via direct", 0 errors. 178 core tests pass. TURN untested
  (no account yet); mobile data untested with ICE.

## Mobile data: hole punching measured, relay needed — 2026-11-20

- After the STUN fix the iPhone learns its public addresses (carrier
  87.95.44.77, home 91.145.90.96). With the cable plugged in, the stream
  routed over Apple's USB device link (fd70:…, IPv6) and sounded excellent;
  that was not an internet path.
- On mobile data, cable unplugged: no route at all. The Mac's probes to the
  iPhone's carrier address went unanswered and the iPhone's punches never
  reached the Mac. The iPhone's public port changed (18515 → 18516) between
  STUN rounds to the same server: a symmetric carrier NAT. With the home
  router's filtering, hole punching cannot work. Owner chose a hosted TURN
  relay; see PLAN.md.

## Mobile data diagnosis — 2026-11-20

- Owner's iPhone on mobile data announced only a carrier-internal IPv4
  (10.x), the iOS 464XLAT address (192.0.0.6) and global IPv6 addresses; no
  public IPv4: STUN never worked on the iPhone (`inet:getaddr` does not
  resolve there). The Mac's IPv6 is private (fda4::/16), so IPv6 cannot
  connect them either. No probe was answered and no punch arrived.
- Fixed: STUN servers resolve with `net:getaddrinfo` (as the iOS bridge
  does; NAT64-translated addresses on IPv6-only networks); each round resets
  the public addresses. Checked on the Mac.
- Fixed: route flapping. The provider re-routed on every punch (22 changes in
  15 s locally, one per address); it now keeps a route while punches arrive
  on it and switches after 5 s of silence (1 change).
- Path counters in the monitor (punches sent/answered; probes answered,
  punches seen, routed, re-routes) and route decisions in each Device's log.
- Found and fixed (from the phone's runtime.log and ba_erl_crash.dump): the
  freeze on Wi-Fi off was the Erlang VM stopping. Turning Wi-Fi off ended the
  wireless Xcode debug session; the default logger handler's console write
  failed with eio, crashed until logger_sup gave up, and the kernel shut down
  ("application_terminated,kernel,shutdown"). Apps now log only to
  runtime.log, as the CLI does. Not network related; also affected any run
  where the console disappears.

## Microphone, peer-reflexive routing, freeze fix, compact monitor — 2026-11-20

- Microphone ON AIR: `ba_audio_capture` (platform independent, replaces
  `ba_mac_native_audio`) serves `broadcast` and `microphone`; platforms list
  their sources (Mac both, iPhone microphone only). Mac shell captures the
  default input (permission via AVFoundation, input latency subtracted); iPhone
  shell uses an input-only RemoteIO with play-and-record session. Captures
  run concurrently (owner: concurrency is the design; an interim
  one-at-a-time limit was removed): the engine has up to 4 capture slots, each
  its own ring, sender and stream. Live: one Device sending system audio and
  microphone at once, received as two active streams and mixed; two sending
  Devices to one receiver likewise; 0 rejected. iPhone microphone builds, not
  yet run.
- Owner on mobile data: audio stopped, returned at once on Wi-Fi: punching did
  not open a path through the carrier NAT. Added peer-reflexive routing: the
  receiver's punch probes carry a token both sides derive from the attempt; the
  provider streams to the address they really come from. Not yet re-tested.
- iPhone freeze on Wi-Fi off: `ba_session_desks` blocked on a dead Reception
  lookup; Session control's send call timed out and crashed, taking audio
  down. Desk send/lookup timeouts now return `{error,unavailable}`.
- Monitor is about a third of its former length: one header line per Device
  with channels, clock line, engine in/out lines, one failures line.
- Open: the iPhone showed about as many rejected packets as accepted with two
  streams (Mac app and Web Device) on air. Not reproducible with current code
  on the Mac (two senders, one receiver: 0 rejected); re-check on the phone.

## Milestone 2: routing, recovery, hole punching — 2026-11-20

- Connectivity checks: the provider routes a stream only to a receiver address
  that echoed its probe token (`BAPR`/`BAPA` engine packets). Live: send
  errors and duplicates went from most packets to 0.
- Recovery: receivers track RTP sequence numbers and ask for missing packets
  (`BANK`, up to three times, 30 ms apart); the sender resends from a 512-packet
  history, only to that stream's routed receivers. With 5% induced loss
  (`audio-engine-sync.escript --loss 5`): 162 dropped, 162 / 159 recovered, 0
  rejected or late. libFLAC's gap-filling silent frames no longer reach the ring.
- Mobile data: owner switched the iPhone from Wi-Fi to mobile data; Session
  control stayed up (it goes through the Reception) but audio stopped (direct
  UDP cannot reach a Device behind carrier NAT). The app also froze when Wi-Fi
  went off; not diagnosed yet (needs the phone's log).
- Hole punching (owner chose it, relay later): each engine learns its public
  address via STUN from its media socket (checked: this Mac's public address
  and port); setup messages carry local + public `ip/port` pairs; the receiver
  probes the provider every 2 s, opening and holding its NAT. Address changes
  are re-announced and re-probed. Not yet tested across real NATs.

## First iPhone playback on the engine — 2026-11-20

- Owner heard Mac → iPhone over the engine: 150 ms with gaps, 300 ms "sounds
  perfect" with about one glitch per minute. Opening Chat / focusing its text
  field on the iPhone made the audio stagger.
- Fixed: the iPhone loopback control failed (`einval`) because a TCP socket is
  an Erlang port too and `send/2` chose by `is_port/1`; reproduced on the Mac
  with the same engine code before and after.
- Fixed: changing the Response time stopped and restarted the speaker, which
  released the iOS audio session; iOS refused to reactivate it ("audio session
  could not be activated"). The engine now has a `delay` command that moves a
  running speaker in place (one re-position; checked on the Mac).
- For the UI stagger (not yet re-tested on the phone): engine packet and
  control threads use `QOS_CLASS_USER_INTERACTIVE`; clock probes slower than
  5 ms (a busy in-process VM) are discarded instead of skewing the mapping.
- Engine counters are in remote diagnostics (`transport.packets`, `.late`,
  `.missing_frames`, `.jumps`, `.duplicates`, `.schedule_error_*_us`; sender
  `.sent`, `.send_errors`, `.capture_*`) and in `beamaudio monitor` as
  "Engine in" / "Engine out" lines; shown when the Device allows speaker
  calibration (analysis). Checked live with two CLI Devices.

## iPhone engine shell; GStreamer removed — 2026-11-20

- iOS runs the engine in-process (`ba_audio_engine_start` → 127.0.0.1 control
  port; Erlang connects with the same `{packet,4}` terms). A closed connection
  releases all streams; a crash report left by the previous run is posted to
  chat at next engine use. Libraries cross-built for iOS from the same pinned
  sources; the iOS OTP runtime's own `libei` is linked.
- Verified: iOS libraries and engine library build; a link test and an
  unsigned `xcodebuild` of the app succeed. Not verified: running on a phone,
  audible playback, the loopback control path at runtime.
- Removed: Apple GStreamer host, iOS GStreamer runtime glue, Mac native-stream
  helper and capture, GStreamer download/packaging scripts, Windows native host
  and its build, `src/Audio/experiments`, the native-stream smoke test,
  AUDIO_ENGINE_INTERFACE.md. Windows builds without audio. 178 core tests pass.

## Session audio switched to the engine on Mac/CLI — 2026-11-20

- Transport `engine_flac_srtp_v1` replaces GStreamer AAC in Sessions
  (`ba_stream_handler_engine`, `ba_engine_media_session`); the GStreamer media
  session and its tests were deleted. The receiver sends `signal.endpoint`
  (X25519 public key, engine port, addresses as one space-separated field:
  signed control forbids JSON arrays); the provider answers `signal.stream`
  with the stream key wrapped by ChaCha20-Poly1305 under HKDF(ECDH, attempt).
  Unit tests cover wrapping and validation; 178 core tests pass.
- One engine per Device (`ba_audio_engine:ensure/0`), started by
  `ba_audio_sup:start_media` before the worker (starting it from the worker's
  init deadlocked the supervisor; found live). Clock probes and the Mac
  capture start are asynchronous, so macOS's System Audio Recording prompt no
  longer blocks Erlang (it did, live, and cascaded into chat crash notices).
- Live: two CLI Devices on one Mac in a real Session (public Reception): the
  receiver's subscription went active and playing; over ~25 s ~7k packets,
  0 late/rejected/re-positioned, missing frames only at start-up. Duplicates
  (one per extra address) are expected until connectivity checks. Not yet
  heard by the owner through the Mac app; iPhone/Windows have no engine yet.

## Own audio engine: debug loop and macOS engine — 2026-11-20

Implemented steps 0 and 1 (engine part) of the plan in [AUDIO_ENGINE.md](AUDIO_ENGINE.md).

- **Chat to file:** `beamaudio monitor` appends every chat entry its Device sees
  to `builds/live/chat.log` (UTC time, Device name, text). Checked with a
  disposable CLI Device: two sent lines appeared within a second.
- **Engine:** C++17 in `src/Audio/engine/` (speaker, capture, net, timing,
  term, crash), macOS shell `src/Audio/adapters/macOS/engine_shell.mm`, Erlang
  owner `ba_audio_engine`. Libraries are pinned, checksummed sources built
  under `builds/` (libFLAC 1.5.0, libsrtp 2.8.1, libsamplerate 0.2.2,
  cpptrace 1.0.4, nlohmann/json 3.12.0) plus OTP's `ei`. FLAC 24-bit, 192-frame
  packets, SRTP AES-CM-128/HMAC-SHA1-80, one dual-stack UDP socket.
- **Crash reports:** checked a segfault and an uncaught exception on another
  thread: reports carry the reason, file:line frames and the last commands
  (keys redacted); the owner stops with `{native_engine_exit, 139 | 134}`.
  Posting them into a live Session chat is implemented but not exercised.
- **Measurement** (`tests/macOS/audio-engine-sync.escript`, 30 s, tone sender
  and two silent receivers on one Mac, loopback, 200 ms delay): no late,
  rejected or re-positioned packets; scheduling error converged from ~20 µs to
  ~1–6 µs mean per receiver, sender ~0–4 µs. This is the engines' own
  scheduling against Core Audio timestamps and reported device latency, on one
  shared clock; not physical speaker timing, not cross-device, not a lossy
  network. ~5–7k frames were missing only at start-up (packets sent before the
  receivers existed).
- **Not done:** Session integration (stream setup, X25519 key agreement,
  replacing `ba_native_media_session`), app packaging, comparison with the
  GStreamer path, owner listening test, iOS/Windows shells.
- `scripts/cli/beamaudio` and `beam-audio` were committed without the executable
  bit (mode 100644); restored locally, commit the mode change.

## Compact Session name investigation and Apple policy preservation — 2026-11-20

Retried the owner's existing compact invitation with a separate, audio-disabled
CLI Inspector. The running Windows Web Device and Inspector discovered and
authenticated each other through public Reception. Both remained at revision 0
with the generic name Session; the creating Device was not reachable and neither
online Device supplied a signed copy of Gossip 1. This is no longer the deployed
Reception protocol mismatch. The Inspector was stopped; the user's Device was
not stopped, reconfigured or renamed.

The compact v6 invitation encodes creator key, nonce and secret, not a name.
The owner explicitly chose to keep it compact and learn the name from signed
policy; do not add the name back to the link. Earlier v5 invitations included it.
A fresh two-Device public CLI check confirmed signed-name propagation at revision
1, zero rejected policies, and name retention after cold restart with the creator
offline. No user invitation or identity was used in that separate test Session.

Found a separate data-loss bug in Apple app startup: an obsolete migration deleted
saved_sessions.term on every macOS/iOS launch, erasing current signed names and
privileges. Removed that startup deletion routine entirely. Legacy transient
snapshot files are not used by the current runtime; current policy memory must
survive. Replaced the old deletion test with preservation checks for both Apple
platforms: both failed before the fix and pass afterward. Core EUnit 183/183.
An additional real public CLI test using iOS startup configuration exchanged a
signed name and retained it after a cold restart with the creator offline.
Apple native app builds/deployment were not performed on this Windows machine.
Already erased policy cannot be recovered from the nameless link alone; it must
arrive from a Device retaining the signed policy. No existing Session name was
invented or overwritten during this investigation.

## Matching Reception deployed to Render — 2026-11-20

At the owner's request, deployed pushed commit
`5f8d0cc4034e45ada7806a9d14e22d77a8b3e45a` with the Render CLI. Deployment
`dep-dc02iubm8hqs739c1et0` is live on `beamaudio`, completed at 13:06:57 Helsinki
time. The service ID in the README was stale (404); CLI service inventory verified
the current `srv-dbu7fih42hec73bpsjv0` against its name, repository, root directory
and public URL. Updated the README to that ID.

Post-deployment public checks pass: /health, signed Ed25519 authentication for two
disposable clients, opening/discovering both mailboxes using the renamed session
field, and authenticated sender-to-recipient message delivery. The test used a
random unused scope, carried no audio or user invitation, and closed both clients.
The previous invalid_message mismatch is resolved on the public service. The two
previous local app URLs were no longer listening, so those windows' peer/name
state could not be verified at those addresses. Existing unit results do not
substitute for that live app/name check.

## Public Session discovery blocked by deployed protocol mismatch — 2026-11-20

Both owner's local apps reported the same Session ID and local admission, but
Reception was connected with `invalid_message` and no reachable peers. A separate
CLI Inspector reproduced the same result with audio consent entirely OFF.
Compact v6 invitations contain creator/nonce/secret, not the Session name; signed
policy from another Device supplies that name. Without discovery, the apps remain
at revision 0 with the generic name and only their own Device.

An authenticated, disposable WebSocket probe on a random unused scope confirmed
that public Reception rejects `lookup` with the new `session` field, but accepts
the pre-rename field and returns `found`. It did not join or alter the owner's
Session. GitHub main is still add951e, preceding the local cleanup/rename commits;
the deployed service demonstrably still uses the previous transport contract.
The current Reception source already implements the renamed contract. Resolution
requires publishing/deploying the matching Reception revision, then verifying
discovery and signed name propagation; no public deployment was performed here.
The source service must not be treated as matching the deployed instance.

Also fixed the CLI entry point to load ba_core defaults before dispatch. Without
that, compact invitation files with the default Reception were silently treated
as invalid because parsing called default_desk before application:load. The exact
owner-supplied invitation now starts the public CLI Inspector successfully.
The Inspector reproduced the service mismatch and was stopped afterward; owner's
Devices were not stopped, reconfigured or hot-patched. No invitation or seed is
included in this report.

## Web saved-invitation startup fix — 2026-11-20

The web startup's auto-rejoin read `state.contacts`, a view assigned only by the
scheduled redraw. Loaded settings were already in the store, but startup could
reach auto-rejoin before that redraw and offer Create instead. It now selects
the remembered invitation directly from loaded snapshots. The already-joined
check likewise reads each live snapshot's contacts rather than the rendered view.
The invitation continues to be stored by `ba_contacts` in `settings.config`.

Reproduced in the existing Chromium harness with a saved Gossip 1 invitation,
clipboard access denied and the first redraw delayed. The regression failed
before the fix and passes afterward; all eight browser scenarios and 35 Node
unit tests pass. Static web assets rebuilt. No running Device was changed or
restarted; the owner's actual Gossip 1 state was unavailable through the local
CLI, so its saved link and live reconnection were not inspected. This is a
confirmed startup race, not evidence that old-format state was the only cause.

## Cleanup pass 3 follow-up — 2026-11-20

- Removed unused per-subscription gain from intent, receiver startup, the OTP
  native-media command and both Apple/Windows native command handlers. No caller
  changed its fixed 1.0 value. Subscription intent is transient Session state;
  no persisted subscription migration is needed. Native volume elements remain
  for playback mute/pause.
- Protocols call the existing `ba_session_passport:exact/2` directly: one exact
  map validator, with the duplicate implementation and forwarding helpers gone.
- Fixed the control smoke's expected root supervisor children after passes 1–3.
  Updated component README terminology/renamed links, removed obsolete runtime
  profile/Inspector claims, and replaced the stale pass-3 handover in PLAN.md.

Validation on Windows: core EUnit **182/182**, DeviceWeb **6/6**, Web UI **35/35**,
Python runner tests **2/2**. Public `cli-api-smoke.py` passed. A separate public
CLI cold-restart check created a disposable audio-disabled Device and a Session,
stopped/restarted it, and confirmed the same Device identity, Session and saved
invitation with Reception offline. Only disposable test Devices were stopped.
MSVC `/W4 /WX /Zs` syntax checking of the Windows native host passed; no native
helper was repackaged and no app was deployed. Apple native compilation and
physical playback were not checked here.

The local `session-reconnect-smoke.py` could not start: compiled Phoenix/Elixir
Reception dependencies are absent in this checkout. Its peer/revocation cases
remain unverified. No production Reception request or deployment was performed.
The committed rename intentionally uses new saved-state filenames/version and
incompatible invitations/wire fields; losing pre-rename return state is consistent
with that migration. New-format return works in the CLI check, which does not
prove the owner's Windows app or cross-device reconnection. Next substantial
cleanup remains the periodic UTC clock, then the shared request behaviour.

## No PowerShell; Windows builds without legacy steps — 2026-11-20

Owner direction: no PowerShell, and nothing builds legacy transports. Every
`.ps1` is gone from both repositories. Windows runs `build.sh` from Git Bash
(or OpenSound's Build.cmd); logic is Python, `.cmd` files call Python directly.
- `scripts/platforms/Windows/setup.py` replaces `setup.ps1` + `erlang-deps.ps1`:
  pinned OTP 29.1.2 and rebar3 3.28.0 (versioned URL), downloaded with Windows'
  `curl.exe` (Python's OpenSSL rejected this PC's certificate chain), verified
  before taking their final name so an interrupted download is retried. Its
  `fetch` is shared by the GStreamer SDK and Reception Elixir downloads.
- Core `build.sh` has a Windows branch: tools, core compile, native AAC host.
  The legacy transport, Python GStreamer runtime, Elixir/Rust/Perl tool setup and
  the unused `windows` rebar profile (`fs`) are no longer built; their scripts
  are deleted. Reception keeps its own Elixir (`ReceptionDesk/run-windows.py`).
- The app window is launched by `ba_device_web_cli` itself (Chrome, then Edge;
  `BA_WEB_BROWSER` overrides, a `.py` stand-in runs under Python because OTP
  refuses to spawn `.cmd`). `open-browser.ps1` is gone.
- `DeviceWeb/run-windows.py` replaces `run.ps1`, keeping the DPAPI
  `identity.dpapi` Web Device seeds; `Start Web UI.cmd` calls it.
- Legacy Inspector Windows scripts removed; use the CLI on Windows.

Validation: both `build.sh` runs from a clean tool state (rebar3 and the
GStreamer SDK downloaded and verified), the app-window lifetime check from
`tests/Windows/shared-web-smoke.py`, DPAPI round trip plus reading the two
existing Web Device identities, DeviceWeb `run.sh --build-only`, Reception
`run.sh --setup-only`. Start Web UI.cmd itself and the full Windows smoke tests
were not run.

## Windows native AAC host — 2026-11-20

Windows had no audio after PCM/Opus were deleted. It now has the native AAC
path. Owner choices: a C++ helper built against the official GStreamer MSVC
package, and FFmpeg `avenc_aac` to keep 320 kb/s (Media Foundation stops at
192 kb/s).
- `src/Audio/adapters/Windows/native_stream.cpp` (`ba_native_stream.exe`) ports
  `GStreamerStreamHost.mm` 1:1 (control protocol, clock mapping, RTCP mapping,
  sink scheduling, watchdogs, stop ACK) with json-glib and Winsock. `atenc`/
  `atdec`/`osxaudiosink` become `avenc_aac`+`aacparse`/`avdec_aac`/`wasapi2sink`.
  ON AIR is one `wasapi2src` loopback (`exclude-process-tree` of BEAM's PID)
  resampled to 48 kHz stereo F32 and fanned out to provider peers, with
  sample-count positions and GstSystemClock host times.
- `ba_windows_native_audio` (capture adapter, same port protocol as the Mac,
  simple `<<1,Rate:32,Channels:32>>` format) and `ba_windows_native_host` (keeps
  one `--host` helper and sets `BA_NATIVE_STREAM_PORT`, restarts with backoff).
  `ba_app_session` selects both for `BA_PLATFORM=windows` when
  `BA_WINDOWS_NATIVE_STREAM_HELPER` names an existing helper. Without it, Windows
  reports sending unavailable and has no output, as before.
- `scripts/platforms/Windows/build-native-stream.py` pins the 1.28.8 MSVC
  installer (SHA-256), installs it once per user into
  `builds/intermediates/Windows/gstreamer-sdk` (no user env var or system
  install observed), compiles with `/W4 /WX`, and packages 34 DLLs + 16 plugins +
  app-local VC++ runtime + licence texts (~43 MB) into `builds/CLI/native-stream/`.
- OpenSound `build.py` copies that to `builds/Windows/OpenSound/audio/`;
  `os_windows_host` sets the helper variable. DeviceWeb `run.ps1 --local-device`
  uses the core build when present.

Validation (this Windows PC): `native-stream-smoke.py` passes against the
Windows helper (244,736 decoded frames, 264 RTCP-mapped packets, mapping in
617 ms, max software schedule error 17.3 ms vs ~5 ms on the Mac, 580 ms jitter
budget; all five lifetime checks pass). A scratch probe with real devices:
WASAPI loopback capture → AAC → silent receiver decoded 239,616 frames, 0 drops;
synthetic → muted `wasapi2sink` rendered 284 buffers, 0 drops, 758 ms jitter
budget after the device's reported latency. eunit: `ba_windows_native_tests`
(real `--host` handshake, port withdrawn on stop), `ba_app_session_tests`
(capability test updated from deleted modules), `ba_native_stream_tests`,
`ba_audio_restore_events_tests`: 16 tests, 0 failures. Packaged app booted
headless with a throwaway identity: `audio/ba_native_stream.exe --host` runs as
BEAM's child on loopback and exits when BEAM is killed.
Not done: no Session-level Windows↔Mac/iPhone stream, no listening test, no
check that the loopback exclusion actually removes local playback, no
microphone, CLI (`ba_cli_device`) still Mac-only. Stale `.beam` files of deleted
modules remain in `builds/intermediates/control` and are copied into app builds.

## Native output latency budget — 2026-11-19

The native jitterbuffer used the entire Session Response time, while the sink
also needed downstream/output lead. The sink offset added render delay again.
The host now uses GStreamer's negotiated downstream latency to reserve that
lead within the existing Response budget, reduces RTP buffering accordingly,
and lets BaseSink submit early for render delay. Capture timestamps, Session
policy and native clock-rate correction remain in force.

The silent native test now simulates a sink with 200 ms render delay and a
20 ms lateness limit. Before the fix it fails with 205 ms presentation error;
afterward it passes with 5.1 ms maximum error, 244,736 decoded frames, 265 mapped
RTP packets, mapping in 621 ms and a 580 ms jitter budget within 800 ms total.
Stop/control loss/timeout/clock expiry/hung-media/source-owner checks also pass.
iOS native source passes a targeted compile check; Mac app packages successfully;
7 native-control tests pass after the diagnostics change. Owner rebuilt both
apps through Xcode and reports **still wavering at 2 s**. Thus the reproduced
software-budget bug is fixed, but the audible wavering is unresolved. Owner
requested stopping for today; no further testing or tuning. The newly enabled
live timing summaries were not read before stopping. Resume from those local
logs next time. Physical synchronization and sound quality remain unqualified.

Added analysis-consented, bounded local timing summaries every five seconds:
clock correction, capture sample-clock skew, decoded/mapped frames/packets,
rendered/dropped output buffers, render delay and jitter budget. No audio data,
SDP or candidate addresses are logged. Initial info-level summaries were filtered
by the default Logger level; corrected to notice. No Inspector remains connected.


## Empty ICE candidate closed native streams — 2026-11-19

Owner clarified the next consent change: Calibration (combined mic/speaker),
Processing (DSP/computing) and Inspect (private data), each Always / Ask / No;
requester-held signed inspection grants persist in its user's memory. Recorded
in PLAN; not yet implemented. The temporary Inspector was stopped on this
clarification; continue diagnosis from the Mac/iPhone's local logs.

- Joined an isolated audio-disabled CLI Inspector and read both app logs. The
  Mac publishes and iPhone clock is ready; answers reach a Mac with no provider.
  Added closure-path/attach/exit diagnostics; a restarted Mac identified
  `signal_send_failed`, excluding the earlier unconfirmed clock-churn theory
  for that observed closure.
- Reproduced GStreamer's empty ICE end-of-candidates event. The stream schema
  rejected empty strings, so sending that valid event closed the media attempt.
  Allow the empty marker while retaining binary type and 1,024-byte limit;
  native GStreamer already accepts it. Both apps require the updated runtime.
- Added a regression through signed control-message sending and receiving,
  including rejection of non-string and oversized candidates. It fails before
  the fix; afterward 41 focused control/native/publication tests pass. Mac app
  rebuilt; iPhone runtime prepared with zero unresolved core imports. No iPhone installation or
  listening acceptance performed by the agent. First owner retry was silent,
  but process inspection confirmed the Mac still ran the pre-fix 21:29 process;
  requested a full Quit/reopen. The exact signal kind and send error are now
  logged too. After the actual Mac restart, owner confirms audible short bursts
  from the iPhone; provider teardown now says `remote_close` every ~3.5 s.
  Requested Xcode Stop/Run on the iPhone to install the updated runtime; its
  remaining use of the old schema is suspected, not yet confirmed.
- Native smoke passes (241,664 decoded frames, 272 RTCP-mapped packets, mapping
  in 493 ms, maximum software schedule error 5.2 ms). Earlier lifecycle checks
  and a disposable real OTP-to-native provider handshake also pass. These are
  software checks, not proof of phone playback or physical synchronization.
- Owner supplied an Xcode crash in libnice 0.1.24 `_tcp_sock_is_writable`
  (`peer:ice`, EXC_BAD_ACCESS), preceded by GLib bad-descriptor warnings. A
  lifetime/cleanup error is suspected, but the root cause remains unproven.
  Do not claim that this signalling fix also fixes the native crash.
- Initial native clock-plan failures now retain their reason instead of being
  flattened into `native_lifecycle_handshake_failed`.

## Native capture follow-up — 2026-11-19

After both apps updated, owner reports one open transport on each Device;
150 ms is silent, 800 ms plays with wavering, and 2 s has the same wavering.
This establishes audible native Mac→iPhone transport, not acceptable quality.
Mac logs also show `native_capture_discontinuity` (capture sample position
before the stream anchor). The capture helper previously rewrote the tap
process list for every system audio-process-list notification, even when the
excluded set did not change. It now compares sets and skips those no-op writes.
Mac helper and app compile/package successfully; owner listening retest pending.
The relation between these writes, observed resets and wavering remains an
inference. Legitimate capture-clock resets still terminate a media stream;
no speculative timestamp-recovery engine or library upgrade was introduced.
Owner retest reports essentially unchanged wavering. Later logs show repeated
`presentation_changed` provider failures; added old/new delay and policy revision
to that diagnostic and rebuilt the Mac. The steady-run log showed manual changes
150→300→800→2000 ms with the same timeline; autonomous policy churn was not
established. Follow-up native output-budget regression/fix is documented above.

## Evening live testing — 2026-11-19

- Gossip ON AIR crash fixed (atom vs binary note kind crashed membership).
- Web Device could not join: its process had run since 17 Nov (old protocol);
  a Mac restart fixed it. Joining a second Session verified with CLI Devices.
- Apps now also log to `runtime.log` in the Device state folder (rotated).
- Receiver logs the reason for discarded stream messages; its first version
  crashed the receiver (fixed, guarded). iPhone audio still not playing; see
  PLAN "Resume here".

## One Mac, one Device key — 2026-11-19

The Mac app lacked admin rights in a Session because it had started as a second
desktop Device: each window/copy took the first free identity slot, and slot 2
is a different key from the creator named in the invitation. Owner decision:
a Mac app always uses its one key. `NativeIdentity.loadDesktop` now always uses
the single identity and refuses a second running copy ("OpenSound is already
running on this Mac"); the app has one window (`Window`, not `WindowGroup`).
The creator is recognized by the public key in the invitation and proves it by
signing; Reception never issues keys (a fresh key is only for a kicked Device,
in the rights plan). Existing slot-2 data is left on disk unused. Validation:
`tests/apple/desktop-instance-smoke.py` passes; Mac Xcode scheme and app build
succeed.

## Mac app ON AIR restored through the native helper — 2026-11-19

The Mac app's ON AIR greyed out after PCM was deleted: the app bundled no native
helper or GStreamer. The app build now builds `ba_native_stream`, copies it into
`Contents/MacOS`, and `scripts/platforms/macOS/package-gstreamer.py` copies only
the selected plugins and the libraries they and the helper load (27 libraries,
17 plugins, 53 MB instead of the ~700 MB runtime) into `Resources/gstreamer`.
`MacErlangRuntime` sets `BA_MAC_NATIVE_STREAM_HELPER` and `BA_GSTREAMER_RUNTIME`.
GStreamer's registry now lives in the Device state folder (writable, outside the
signed bundle) and plugin scanning runs in-process (`GST_REGISTRY_FORK=no`).
`native-stream-smoke.py` accepts the same two variables and passes against the
bundled files; a cleanup race in its lifecycle check (broken pipe after an
intended helper exit) is now tolerated. Not yet: the Mac app still cannot play
received audio (no native receiving host in the app), and ON AIR was not
pressed in the running app. Dev builds rely on `DYLD_LIBRARY_PATH`, which a
hardened-runtime release build would block.

## One audio transport: PCM and Opus deleted — 2026-11-19

Owner decision: native AAC (GStreamer RTP) is the only transport; delete PCM and
Opus now and accept the gap. Deleted: PCM and Opus stream handlers, packet codec,
Erlang Mixer/mix, PCM media session (ex_webrtc data channel), PCM input, meters,
presentation/RTP-time helpers, Mac/iOS/Windows PCM adapters (Erlang, Swift, C++),
`DeviceAudio.swift`, `opus_capture.inc`, the Opus/PCM build steps in the CLI, Mac
and Windows builds, and their tests. `audio_input.mm` builds only the native
helper. Native is no longer gated by `BA_NATIVE_STREAM_TRIAL`: the iPhone always
starts its native host, the CLI always uses the native helper, and the receiver,
source, stream protocol and handler selection accept only `gst_aac_rtp_v2`.
`ba_no_capture` reports sending unavailable on platforms without native capture.
Native ICE server selection moved into `ba_native_media_session`.

Validation: eunit 219 tests, 0 failures; xref shows no calls to deleted modules
(ExWebRTC entries are xref's existing blind spot for Elixir). The native helper
rebuilt from the native-only `audio_input.mm`. `native-stream-smoke.py` passes:
253,952 decoded frames, 283 RTCP-mapped packets, mapping in 231 ms, max software
schedule error 5.1 ms, lifetime checks (control EOF/timeout, clock expiry, hung
media, source-owner EOF) pass. The PCM end-to-end test was deleted with its path.
Builds (follow-up): `build.sh all`, the Mac app `build.sh`, and the Xcode "OpenSound
iPhone" and "OpenSound Mac" schemes (unsigned) succeed. Fixes: core `build.sh`
built the deleted Opus preparation; the iPhone runtime used the deleted
`IOSBroadcastAuthorization`. The iPhone app also no longer suspends audio when it
goes to the background (it used to disconnect every stream unless broadcasting),
per the owner's background-playback requirement; background playback on a
phone is not yet observed. No listening test.

## Join from a copied invitation (OpenSound UI) — 2026-11-19

When OpenSound starts or comes to the foreground, a `beamaudio://` link newly
on the clipboard opens the Join dialog, filled in, unless a remembered Session
(`contacts.sessions`) already has that link (each Session has one permanent
link) or the same link was already offered. On startup this runs before the
automatic return to the last Session. It never opens over another dialog.
Apple hosts read through a new `native_clipboard` bridge method that only reads
when the pasteboard change count moved and it holds text or a URL; the browser
(Windows app window, web) uses `navigator.clipboard.readText()` and stays quiet
where the browser refuses. Logic: `WebApp/public/clipboard-invitation.mjs`.

Expected platform behaviour, not yet observed: iOS shows its "Allow Paste"
prompt the first time new clipboard text is read (Settings can set Paste from
Other Apps to Allow); recent macOS may show a similar paste prompt; Chrome/Edge
ask once for clipboard permission. Validation: web unit tests 33 pass
(node@22); OpenSoundKit `swift build` for macOS succeeds; the iOS branch and the
apps were not built or run.

## Session requests through the pipeline — 2026-11-19

`privilege_request`, `privilege_release`, `rename_request`, `remove_request` and
`ended` left the membership channel. They are one signed control operation,
`session.request` with a `kind`, validated by schema, authorized by the
`ba_device_request` rights table (rename: on_air; remove and End: end_session;
privilege ask/release: anyone) and executed by membership on the grant holder or
target. Always/Ask/No for rights requests is `ba_device_request:approve/2`;
pending requests stay in membership's per-Device list. End no longer needs the
pairing token; `pairs` bookkeeping was removed. Local consent asks (speaker,
microphone, calibration) also call `approve/2`. Publisher stream admission and
execution-time consent checks in adapters stay where they are.

Remaining outside the pipeline: admission. Control accepts packets only from
peers that completed the membership HMAC pairing, so pairing is still the
Session-wide authentication step.

Validation: eunit 269 tests, 0 failures. Local-relay smokes
`session-moderation-smoke.py` and `crash-chat-smoke.py` pass.
`session-privileges-smoke.py` passes every privilege request/answer step, then
fails twice at the clock timeline check after the first grant holder leaves; not
yet diagnosed, likely from control v2 (no standing links between remaining
Devices). No app build or live check.

## Request approval and verification direction — 2026-11-19

Owner clarified that the Device receiving/executing an action approves the
request through one common pipeline, including requests from a Manager. Approval
can be automatic but remains an explicit stage with identity/authorization
checks before execution. Managers receive no extra privileges from placement.
Record this as the next control design, alongside on-demand relationships and
local signed-policy verification; it is not implemented by the cleanup passes.

The current control protocol verifies an Ed25519 signature on every received
control envelope and checks locally installed Session policy. A one-shot
microbenchmark on this Mac ran 5,000 OTP crypto signature verifications in
202.1 ms, approximately 40.4 microseconds each. It used a generated diagnostic
key and a small constant message, with no real identity, network or Device work.
This measures the cryptographic primitive only, not parsing, delegation chains,
full approval latency, phone performance or hostile traffic capacity.

Owner decision after that measurement: **do not cache verification results**.
Verify request signatures and supplied grant/delegation evidence per request,
then check replay protection, current Session policy/revocations, local consent
and the explicit approval decision. Signed Session policy and revocation records
remain necessary state; they are not cached successful-verification decisions.
This supersedes the earlier caching recommendation. No request/approval
implementation or live behavior changed in this discussion.

## Second unused-code cleanup — 2026-11-19

Removed the old Windows meter-only capture server and its unused native helper
(`ba_windows_audio` / `audio_input.cpp`), plus the abandoned Python WebRTC receiver
left after the first pass removed its launcher. Current Windows capture/playback
use `ba_windows_input`, `ba_windows_output`, `audio_capture.cpp` and
`audio_output.cpp`; their callers/build inputs are retained.

Removed the obsolete per-packet GStreamer scheduling planner, its five tests,
standalone proof/escript and Windows proof launcher. Removed the unreferenced RTP
target-extension prototype/tests for that superseded design. The live legacy
Opus path has separate RTP target handling and remains wired; it was not mistaken
for dead code. The native AAC timing/lifetime checks remain the maintained
replacement. Removed an unused native capture-position accumulator; actual PTS
continues to use Core Audio sample positions.

The retained comparison had imported SDK setup from the removed proof. Extracted
that setup to a small `experiments/gstreamer/runtime.py` and reused it from both
the comparison and raw-audio measurement tools, removing their duplicate loader.
Updated experiment instructions and current architecture documentation instead
of leaving commands for deleted implementations.

Validation: core compile and **268 remaining EUnit tests pass** (five removed
tests belonged to the retired planner); all three receiver-analyzer tests pass.
The shared runtime loads pinned GStreamer 1.28.8 and finds the required WebRTC/
jitter-buffer factories without starting media. Mac native-host syntax and
remaining Python entry-point checks pass. No Windows build, app build/deployment,
new listening test, broad registered-suite run or live Device operation.
Core test log: builds/test-results/cleanup-pass2-20261119/core-eunit.log.

Scale requirement recorded in AGENTS.md, ARCHITECTURE.md and PLAN.md: ordinary
Devices must avoid periodic Session-wide pings/scans; routine checks should be
scoped and concurrent. Inspection confirms that explicit CLI `monitor --all`
collects peers concurrently, but current control still scans authorized peers
and maintains their links from a 250 ms tick. That is an existing scaling limit,
not removed or benchmarked here. Cleanup adds no polling, fan-out or central
coordinator; topology/liveness redesign remains separate work.

## First unused-code cleanup — 2026-11-19

Owner reports audio works OK, pauses the audio migration and requests an
incremental cleanup before committing. Removed the uncalled receiver-only
`ba_audio_engine` selector, its two adapters/shared socket binding, the unused
per-packet GStreamer control helper and unused Windows playback launcher. Removed
their dedicated tests and obsolete execution-gate assertions. The stream-handler
behavior no longer requires the uncalled `output_control/2` callback or the removed
engine's types; actual native controls remain on the owned Media Session.

Removed the two iOS receiver hosts never constructed by the app, their old Opus
receiver/custom output implementation and Google WebRTC framework/header/resource
packaging. Extracted the static GStreamer initialization still needed by the AAC
trial into `IOSGStreamerRuntime`, which does no transport, playback or event-loop
ownership. It validates the actual AAC pipeline factories and propagates an
initialization error to the native host. The libwebrtc comparison's minimum-delay
binding now lives with that experiment; unused RemoteIO timing helpers were
removed. The working PCM path, opt-in Opus handler and native AAC trial remain.

Validation: core compile and all **273 remaining EUnit tests pass** (11 removed
tests belonged to the unused implementations). Targeted iOS arm64 compiler checks
pass for the small runtime initializer and shared native stream host. Xcode
project syntax/reference checks and runtime-preparation syntax pass. No full app
build, deployment, live setting change, audio listening or broad test-runner pass.
See the current Audio README for ownership/usage; the obsolete engine interface
documentation was reduced to the implemented contract and retained media paths.

Capture separation discussion: Core Audio process taps can exclude our playback
while other apps' audio is captured on the same physical output. Existing Mac
capture already excludes the configured playback-helper executable across local
instances and refreshes the process list. Coverage across different builds or
future native output hosts still needs verification; no capture behavior changed
in this cleanup. This can be handled in the native adapter without moving audio
through Erlang or adding a virtual audio driver.

## CLI confirmation of the active audio path — 2026-11-19

Joined Paavo 007 with a fresh, audio-disabled Inspector through the public CLI.
After discovery settled, both Mac and iPhone returned current metrics. The
running Mac runtime has no `BA_NATIVE_STREAM_TRIAL` setting and uses
`ba_audio_input`; the catalogue advertises legacy float32 PCM. The iPhone reports
the Erlang Mixer and the existing iOS output backend. **The observed stream is
legacy PCM, not the new native AAC trial.** This resolves the uncertainty in the
earlier listening report for the presently running apps; it does not prove which
settings every earlier app instance used.

Across about 30 seconds: Mac sent 2,847 media packets and its capture-drop count
increased by one. iPhone received 2,823 packets, submitted 1,435,392 frames, and
dropped **21 overlapping blocks**. Its late/missed-target counters did not grow
in that interval; two additional long mixer wakeup gaps were recorded. The
cumulative maximum mixer wakeup gap was **3,074 ms**, not a newly measured stall
duration. Receiver and source reported Response time **840 ms**; the older local
Web Device still reported 150 ms. Capture and phone speaker both reported running
with fresh nonzero meters. Counters do not establish audible output or explain
every discontinuity, but ongoing overlap rejection is confirmed independently
of the historical lateness counts.

The native AAC implementation therefore still needs a real-device test with its
profile positively selected. Do not infer AAC codec quality from this legacy
run or expand the Erlang media path to address it. No capture, playback, Response
time, consent or app-instance settings were changed. The temporary Inspector was
stopped after collecting the samples. Private local snapshots and a bounded
summary are in builds/CLI/private/audio-path-check/; invitations are not copied
into this report. No implementation changes or automated test run.

## Manual Mac → iPhone feedback — 2026-11-19

Owner reports music plays and iPhone speaker activation stays on reliably, but
quality is imperfect and playback remains discontinuous. Mac ON AIR behavior
was incorrect; the exact start/stop/button-state failure needs clarification.
50 ms Response time is too short in this run; other tested values worked.
Switching from 50 ms to Automatic produced roughly 10–20 seconds of glitchy
audio before settling around 150 ms. At 150 ms playback works but still has
interruptions. This establishes audible playback, not music-quality acceptance
or synchronized speakers.

**Backend qualification remains open.** Read-only CLI inspection through the
existing local Web Device sees a `Mac default output` offer with a PCM descriptor
and no native handler/transport marker. This is a legacy offer, not evidence for
`gst_aac_rtp_v2`. Direct Mac/iPhone metrics timed out, so that catalogue observation
does not conclusively identify the entire listening run. Do not count it as
native AAC acceptance without confirming the active offer/backend. No settings,
audio toggles or user Devices were changed during inspection.

Code inspection: legacy lateness summaries run every five seconds, consistent
with multi-interval Automatic settling but not a proven explanation for this
run. The native trial does not yet submit lateness advice to Automatic and
currently recreates streams on Response-policy changes. Both remain step-4 gaps.

Reverse ON AIR testing is blocked by this build's explicit iOS ≤26 capability
gate. Its other-app capture implementation uses the iOS-27 ScreenCaptureKit path;
there is no ReplayKit broadcast extension for iOS 26. Microphone sharing remains
available through the existing path; it would not qualify reverse native AAC.
Apple documents the older [ReplayKit broadcast-extension mechanism](https://developer.apple.com/documentation/replaykit/rpbroadcastsamplehandler).
No implementation changes, build, deployment or automated tests in this feedback
triage; current code and user observations were inspected and recorded.

## Native Session-clock scheduling — 2026-11-19

Connected plan step 3 in the opt-in AAC trial. New `ba_audio_native_clock` maps
five local native clock probes through the existing Session presentation API;
the lowest-round-trip observation establishes the clock before prepare. Refreshes
every five seconds command bounded ±500 ppm correction without a clock phase
step. Native mapping expires after twelve seconds independently of control
heartbeats. A changed Session timeline or Response-policy revision ends the
stream; the source publication rebinds when the Session timeline changes.

Core Audio sample positions and the first matching host-time anchor determine
capture timestamps. A private calibrated GstClock supplies the Session reference
in the NTP epoch; native RTP/RTCP sender reports carry the sample-clock mapping.
The receiver uses GStreamer's reconstructed reference timestamps, gates unmapped
packets and schedules output at capture time plus Session Response time, accounting
for native pipeline latency. A short initial sender-report burst fixes an observed
4–5-second acquisition wait when the first report precedes usable RTP state.
The media profile is now `gst_aac_rtp_v2`; both hosts must rebuild, with no
fallback to unscheduled v1 media. PCM/encoded audio remains entirely native.

Validation: core compile/EUnit **284 tests, zero failures**. The native helper
builds and shared iOS source passes a targeted arm64 compiler check. The silent
synthetic test uses a reference three hours away from OS UTC: both peers connected,
mapping acquired in **427 ms**, two clock calibrations occurred, **243,712 frames**
decoded, and maximum software-sink target error was **5,074,897 ns**. Both stops
were confirmed. All five native lifetime cases pass: control EOF/timeout, expired
clock mapping despite live heartbeats, blocked media loop and source-owner EOF.
The test runner now declares this smoke's macOS/helper prerequisites.
Logs: builds/test-results/native-clock-20261119/.

Limits: this measures local software scheduling, not Session clock accuracy
between Devices or physical speaker synchronization; status stays
`synchronized=false`. Local control RTT is exposed, not a global uncertainty
bound. Real Mac capture → iPhone listening, full app builds/deployment, hardware
rate correction and physical stop tail remain untested. Demand-based capacity,
combined queue accounting, loss recovery and seamless policy changes remain step 4.
No live Devices were changed.

## Full registered test run — 2026-11-19

Ran OpenSound/scripts/test-all.sh against the current checkout: all 60 registered
suites/scenarios were selected. Result: **35 passed, 14 failed, 11 unavailable**.
The core EUnit suite passed all **283 tests**. Native AAC media/lifetime smoke,
OpenSoundKit Swift and web frontend tests passed. Clock production cadence,
125-second renewal and maximum-delay renewal also passed.

The full suite is not green. Failures include DeviceWeb's socket-bridge test,
the older core Swift UI tests (removed ChatRuntime/ChatSnapshot types), older
control/layout/reconnect/identity assertions, two clock/startup/reference-restart
audio cases and legacy Reception/transport/trust smoke tests. Follow-up triage
found **no confirmed AAC-refactor regression**: runtime scenarios also fail
with the pre-refactor modules, while two fail at different timing/connectivity
assertions; stale UI/launcher/API assertions are unchanged. This is a bounded
comparison, not proof that every failure has the same cause. See
[the triage report](TEST-TRIAGE-2026-11-19.md). No failing application/test code was changed in this
verification. Unavailable scenarios need another platform, missing bundles,
BA_GSTREAMER_PYTHON or the configured Chromium executable.

Machine-readable results:
builds/test-results/20261119-092300/summary.json.
This supersedes any interpretation that the earlier focused checks established
an entirely passing repository suite; device listening remains unverified.

## Native AAC stream prototype — 2026-11-19

Implemented the first opt-in native Mac source → iPhone receiver path, using
Apple AAC-LC at 320 kb/s stereo and GStreamer RTP/WebRTC (DTLS-SRTP). The owner
clarified that high-quality music compression is acceptable and approved this
recommendation; the earlier bit-exact float requirement no longer applies to
this selected profile. Source format stays float32 metadata; `atenc` currently
requires native 16-bit PCM input. No custom codec, voice processing or Erlang
media forwarding is added.

Core changes: a native Core Audio helper build drains capture within native
code; an OTP source adapter publishes the explicit `gst_aac_rtp_v1` transport
profile; the existing Audio supervisor dispatches its native Media Session;
subscription output/gain bypass the Erlang Mixer. Local native control is
versioned/generation-fenced JSON only. The new session registers for consent
revocation, monitors required owners/supervisors/registry, checks authorization
on heartbeats and waits for correlated native stop completion. Source helper
ownership is tied to its requester and required OTP owners.

Native lifecycle: control socket EOF starts teardown independently of the media
loop; missing control expires after two seconds. A 1.5-second stalled cleanup
forces helper/host exit. Source-pipe loss forces the Mac helper out even during
startup. No detached media process is created. iOS reuses IOSAudioSession's
existing shared acquisition/release mechanism so stopping one playback client
does not deactivate another recording/output client.

Validation: Mac helper builds. Native synthetic AAC → RTP/WebRTC → decode with
silent output connected both peers, decoded 105,472 frames in the recorded run,
and confirmed both stops. Native checks pass for control EOF, control timeout,
stalled media-loop forced exit and source-owner EOF. Focused Erlang engine,
setup/app and native ownership/profile checks pass: 24 distinct tests, including
all six final native tests after adding registry-loss coverage. iOS native source and
Swift session/bridge API pass targeted compiler checks; Xcode project syntax
passes. Initial socket tests were denied by the execution sandbox and passed
when rerun with loopback access. No live Device was inspected or changed.

Limits: **development trial only**, `BA_NATIVE_STREAM_TRIAL=1`; default remains
legacy. At this prototype stage Session timing was not connected; the later
step-3 work above supersedes that limitation. Status reports synchronized=false.
Buffer-demand policy and the
combined ten-second queue budget are unqualified (trial starts at 800 ms).
TURN is explicitly unsupported in this new binding. Full iPhone/Mac app builds,
real capture → iPhone connection/listening, OS route changes and physical stop
tail/speaker synchronization were not tested. Other inputs remain legacy.
Usage and exact continuation are in src/Audio/README.md and PLAN.md.

## Native backend selection and control contract — 2026-11-18

Selected GStreamer for the first complete native stream integration after
inspecting the existing GStreamer/libwebrtc bindings, isolated scheduling and
receiver experiments, production Media Session and OTP consent/stop machinery.
The selection is based on explicit media timeline/lifecycle control, not a claim
that the earlier tone comparison proves superior music quality. NetEq's current
binding does not execute Session presentation or explicit rate correction.

Recorded the replacement control contract in AUDIO_ENGINE_INTERFACE.md, with the
older per-packet receiver interface marked legacy. OTP remains the authority:
streams must stop on owner/supervisor/authority/runtime loss, including forced
native termination after bounded cleanup. Endpoint loss triggers teardown but
is not a stop acknowledgement. Variable native buffering is supported by design
up to ten seconds, not a fixed ten-second prefill, and must be flushed on stop.

Concrete gaps found: iOS GStreamer close returns after queuing teardown; Windows
receiver teardown and helper exit depend on the GLib loop; the shared native
binding closes its socket without confirmed stop and refuses the current
profile. The receiver engine abstraction has no production session caller in
this checkout. Existing prototypes cannot be described as an integrated path.

Validation: source inspection and primary OTP/GStreamer/NetEq documentation;
documentation diff/links checked. No runtime sources changed, backend enabled,
compilation, automated tests, app build, deployment or live Device operation.
Step 1's assessment/contract are recorded; its lifecycle implementation is still
open, beginning with a disposable endpoint and native crash/stop enforcement.
The five implementation steps and retained legacy issues are in PLAN.md.

## Listening after the initial clock burst — 2026-11-18, 22:49–22:54 Helsinki

The owner rebuilt and confirmed immediate playback, then reported odd sound,
possible gradual degradation and improvement after restarting the speaker.
Later reports explicitly said deterioration had stopped and sound remained OK.
The Inspector confirmed five initial samples completed, the same iPhone runtime,
and no further clock filter resets. In one 43-second comparison the Mac had no
new capture drops; iPhone failures rose by 93 late inputs, 20 missed handoffs,
30 native late blocks and 27 overlaps. Overlaps recurred about every 1.5 seconds,
including while the master reported no remaining correction. Response time
was manual 150 ms. This is ongoing packet loss, not proof of worsening quality.

The native output was reopened between observations: its counters restarted
and host-clock calibration RTT improved from 26.163 ms to 2.451 ms while the
Session clock reset count stayed at one. Recalibration is a possible contributor
to recovery, not an established explanation. A subsequent one-second recording
showed advancing output and bounded queues, with no captured progressive buildup
to silence; the owner's report of the earlier decline remains unresolved.
No audio settings or runtime code were changed during this inspection. The
recorder and exact audio-disabled Inspector were stopped afterward.

## Rapid initial clock calibration on idle join — 2026-11-18

Clock acquisition already started on membership; subsequent measurements now
use a bounded initial burst instead of five-second spacing. The existing
supervised clock worker requests up to five samples at 250 ms spacing, keeping
one request in flight, and completes two seconds after the first valid reply
if fewer arrive. The lowest-RTT observation directly sets the initial mapping
before audio scheduling is allowed and seeds the ordinary median filter.
Raw time remains visible from the first authenticated reply. `presentation/1`,
`to_monotonic/1` and automatic subscription restoration wait for initial
calibration, not for the full 20-sample window. Later corrections retain the
existing slew; already assigned targets are not rewritten. Diagnostics expose
initial completion, sample count and selected RTT. No wire protocol change.

Validation: core compiled; 35 focused clock/filter/mapping/subscription/diagnostic
checks pass. Tests cover raw-time visibility with audio fenced, direct removal
of a provisional 100 ms error without a long slew, and completion on the sample
count or timeout. The signed two-Device idle-join check with production tracking
cadence observed raw time at 0.17 s and five-sample completion at 1.37 s, with
zero pending correction and audio scheduling then enabled while the median
window remained warming. These are local software checks,
not a measured acoustic alignment guarantee. Mac/iPhone apps were not rebuilt
or deployed. ON AIR return recovery, receiver stalls, master placement and
same-source overlap rendering remain separate unfinished work.

## Clock audit and recovery report — 2026-11-18

The owner reports that restarting the iPhone now restores playback quickly
without pressing buttons, but Mac ON AIR off/on did not resume until the iPhone
speaker was muted/unmuted. This distinguishes successful saved-intent restoration
in that restart from a still-failing source-return path; its cause was not
captured. Receiver code intends automatic subscription restoration and retries
inactive output every 250 ms, so manual toggling should not be required.

Source audit confirms that `synchronized` gates mapping authorization and
freshness, not measured clock accuracy, remaining slew or uncertainty. An initial
100 ms mapping error needs 200 seconds to remove at the configured 500 ppm,
after a correction check (every 30 s). This is a concrete possible long-settling
mechanism, not a proven explanation of the reported startup wait. Master choice
still follows the original reference or sorted online ON AIR privilege holders,
using each Device's local presence view. Active broadcaster placement and a
shared master announcement remain unfinished. See SESSION_TIME.md for the audit.
No runtime changes, app builds or new tests were performed for this analysis.

## Rebuilt Mac → iPhone listening recheck — 2026-11-18, 22:12–22:16 Helsinki

The owner reported roughly three minutes between enabling the speaker and
hearing music, followed by fragmented playback, possibly worse while typing on
the broadcasting Mac. Read-only CLI snapshots did not capture usable remote
diagnostics before sound began, so the cause and precise duration of startup
remain unproven. The first usable sample already had a full, ready clock,
41,980 cumulative native late-block failures and fresh native playback. Those
cumulative failures cannot be assigned to the startup interval from this sample.

The same Mac/iPhone instances remained running. From 22:14:49 to 22:15:49, the
Mac's capture drop count stayed at 34 while 5,554 more capture blocks were
published. The iPhone counted 1,016 additional late input packets, 51 missed
handoff targets, 64 native late blocks and 33 overlapping packets. Its maximum
Mixer wakeup gap increased from 2,000 to 2,663 ms, and long wakeup gaps increased
from 22 to 34. The clock stayed ready at 20/20 samples without another reset;
engine/player and speaker route remained active. Response time was **manual
150 ms**, not the previously successful 800 ms. This establishes deadline and
overlap failures during the listening report, not their complete root cause
or a correlation with individual keystrokes.

Source inspection confirms eight native Mac capture slots (about 85 ms for
the observed 512-frame/48-kHz callbacks). The shared capture drop count combines
try-lock contention, a full ring and invalid/oversize buffers; it does not
identify which occurred. From 22:12:45 to 22:14:49 it rose by five, so capture
loss also exists, but increasing that queue alone cannot explain or resolve
the later breakup with no new capture drops. No playback settings or runtime
code were changed. No build or tests were needed for this inspection.

## Raw clock availability and reproduced clock-slew drops — 2026-11-18

The master now seeds its host clock immediately, including cold provider
handover; configured SNTP can refine it through the existing slew. External
reference failure remains visible but no longer removes a usable host mapping.
A follower creates a mapping from its first authenticated four-timestamp sample.
Filter fullness is separate: `estimate_quality: provisional` identifies a warming
window, and `raw_offset_ns` exposes the raw measurement as a canonical decimal
string. Partial medians refine the existing mapping without stepping it.
Membership, sample freshness, authorization and post-resume fresh-sample barriers
still apply. Received packet targets are neither reconstructed nor rewritten.
Legacy `filtered_utc_time` names the mapped estimate even while provisional.

Validation: 33 focused clock/filter/subscription/restore/diagnostic checks pass.
A two-Device signed-control check with production 5-second sampling and a
20-sample filter obtained usable raw time after 0.28 seconds while still warming.
This is local software evidence; no app rebuild/deployment was performed.
Provider selection still prefers the original reference. Authoritative placement
on a broadcasting Device and periodic push remain unfinished.

A deterministic exercise of the real clock mapping and PCM mixer found another
concrete cause: 100 contiguous 512-frame/48-kHz blocks had zero drops under a
steady mapping, but 25 `overlapping_packet` drops during a -500 ppm source-clock
slew. PCM bytes and transport were unchanged. Mapped start intervals shorten
while block durations remain nominal; tiny overlaps discard entire blocks.
This proves a mechanism, not its fraction of the live phone's failures. Core
Audio callback timestamp jitter and native clock-map uncertainty remain suspects.

The owner's proposed timestamped audio regions fit overlap-add, crossfading and
continuous resampling. Proposed direction: continuous per-source rendering state
feeding steady hardware-rate output, independent sounds summed, deliberate
splices crossfaded. Fading every packet would modulate continuous audio; summing
duplicate parts of one source can boost amplitude or cause interference. Start
targets remain explicit; rate-correction duration must also be defined. This
rendering change is not implemented.

Primary references: [GStreamer audiomixer](https://gstreamer.freedesktop.org/documentation/audiomixer/audiomixer.html)
supports synchronized live mixing; [libsamplerate streaming API](https://github.com/libsndfile/libsamplerate/blob/master/docs/api_full.md)
smooths ratio changes while retaining state; [WebRTC NetEq](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/audio_coding/neteq/g3doc/index.md)
provides time stretching and recovery merging, but its adaptive playout must
not silently replace assigned targets. No backend was selected or substituted.

## Monitored iPhone cold start — 2026-11-18, 21:41–21:44 Helsinki

At the user's request, recorded one-second signed CLI observations through one
audio-disabled Inspector while the Mac kept broadcasting and the iPhone app
was restarted. No playback settings or runtime code were changed during the
experiment. The recorder and exact Inspector were stopped at the end; user
Devices remained running.

The new iPhone runtime first appeared at 21:41:31 with 1/20 clock samples.
At 21:41:36 its speaker reported `output_or_clock_unavailable`, still acquiring
the clock. Repeated speaker toggles produced disabled → ready → error states
while samples accumulated; the clock was never reset again (reset count stayed
2). At 21:43:07 the 20th sample made the clock ready and speaker running;
completed native output was observed at 21:43:08. The startup wait was about
95–100 seconds, rather than a failure to maintain the native output engine.

By the final 21:44:08 sample, the same runtime had completed 2,827,264 frames,
with fresh 7-ms completion age, speaker volume 650/1000, an open transport,
no suspension and no pending output stop. The owner confirmed audible playback.
Automatic Response time rose from 532 to 630 ms. There were 133 discarded blocks:
92 late arrivals, 39 overlaps, one native late block and one handoff miss.
This confirms about a minute of software playback progress after acquisition;
it does not qualify acoustic synchronization or all recovery paths.

Confirmed UI/control mismatch: `speakerStatus` presents a row error as muted,
but the click handler toggles saved `live.muted`, which can still be false.
The first click therefore mutes an already muted-looking icon; the second
unmutes it. The UI also depicts an unmuted desired state as active before
output is actually ready. Pending correction: preserve the saved speaker
choice across startup, represent clock acquisition as waiting, and settle
genuine start failure/timeout to a retryable muted state with one-click retry.
The experiment identified this behavior; that correction is not implemented yet.

## iPhone speaker recheck: system volume zero — 2026-11-18

The public CLI joined the remembered Session as an independent audio-disabled
Inspector. Two fresh samples of the same iPhone runtime, 15.6 seconds apart,
showed Playback consent and speaker `running`, engine/player running, fresh
non-silent submitted-output levels, and completed frames increasing from
151,808 to 885,504. The native route was `speaker`, suspension was false and
stop was not pending. Both samples reported system output volume **0/1000**.
The user was asked to raise iPhone media volume while OpenSound is foregrounded;
audibility after that action remains unconfirmed. No audio settings, consent or
runtime code were changed during this recheck.

Automatic was active and shared Response time rose from 155 to 175 ms between
samples. Some late/overlap drops continued; software counters do not establish
acoustic playback or qualify the automatic curve. The exact Inspector created
for this check was stopped afterward; user Devices were left running.

## Audible iPhone playback; Automatic Response time — 2026-11-18

The owner confirmed that Mac→iPhone audio plays at 800 ms Response time, after
shorter settings caused intermittent playback. Fresh CLI observations showed
the updated iPhone's native engine/player running on the speaker route, volume
600/1000 and advancing native scheduled/completed frames. Prior missed-target
and native-late drops were present. This is user-confirmed audible playback;
sustained quality and acoustic synchronization remain unqualified. The exact
Inspector created for the recheck was stopped; user Devices were not changed.

Implemented the owner's follow-up: the shared Mixer summarizes missed output
times over five seconds. Two or more discarded blocks trigger a signed chat
warning, at most once per 30 seconds per Device. Measured lateness is averaged
and added to the observed Response time to estimate the full requirement.
Incoming late packets, Erlang handoff misses and iOS native late rejections are
covered. Unknown lateness is reported without a guessed recommendation. iOS
handshake v3 adds the native overshoot in nanoseconds; v1/v2 replies remain
accepted. Other native backends retain their existing diagnostic limitations.

The existing Automatic radio choice is enabled. Settings editors (`grant` or
`on_air`) opt the Session in; an ordinary Device with `time_read` can then submit
an authenticated absolute minimum, not change the mode or choose the policy.
The existing clock authority alone commits and broadcasts a revisioned shared
Response time. Manual values turn Automatic off. It raises future source targets
only; it neither retimes assigned packets nor decreases the delay.

For current delay C and measured deficit D (ms), the increase is floored from
`D * 300 / (max(300,C)+D) * (min(2700,3000-C)/2700)^2`.
This limits single large spikes and increasingly resists growth around 300,
600 and 1000 ms. A 100 ms deficit adds 75, 33, 14 and 1 ms at C=300, 600, 1000
and 2000 respectively; it adds zero near 3 s. Automatic never raises beyond
2999 ms; existing larger manual settings are not silently lowered. The chat
warning still shows the full measured requirement, including when weighting
prevents an increase. This curve is an initial policy, not a listening-qualified
estimator or proof that additional delay will cure every playback failure.

Validation: 58 focused Erlang checks and 26 frontend state checks pass; shared
frontend syntax and iOS Swift type-checking pass. Prepared iPhone runtime
refresh passes with 111 core modules, 809 imports and no unresolved calls.
A two-Device local integration
check confirms an ordinary reader's signed request raises the shared Automatic
value from 150 to 330 ms, cannot enable the mode, and cannot override manual
800 ms. It uses disposable Devices and no audio hardware. No new build was
deployed and Automatic was not enabled in the user's live Session. Rebuild all
participating apps (and restart Web) before testing the new policy messages;
manual-mode wire payloads keep their previous shape.

## iPhone output recovery and CLI Session memory — 2026-11-18

An independent audio-disabled Inspector joined the user's live Session through
the public CLI. Mac system capture was running with non-silent capture levels.
The iPhone had Playback consent, a synchronized clock and an open media
transport, but reported `native_stop_unconfirmed`, `output_stop_pending: true`
and a previous `output_closed` failure. Its submitted-output meter was about
15 minutes old: historical rendered frames did not mean ongoing playback.
The original output closure's OS cause remains unknown. Historical native-late,
late-packet and overlap drops remain separate timing problems.

iOS output now advertises local handshake version 2. If its original socket
cannot acknowledge stop, Erlang closes that socket and requests an explicit
stop acknowledgement on a fresh connection to the same native listener. The
listener serves connections serially and acknowledges only after the previous
engine/session cleanup has returned. Missing acknowledgements and older
bindings remain fenced; EOF is still not accepted as stop confirmation. Normal
stop also releases the audio session before acknowledging. Targets, Playback
consent and buffer policy are unchanged.

The CLI monitor now privately remembers its last selected Session under
`BA_CLI_HOME` (the normal Device-state directory by default). Both an explicit
invitation and monitoring a named Device remember the selection. A later
`beamaudio monitor --all` rejoins it, including after its observer was stopped.
`--invitation-file` selects another Session. `--no-user-state` skips remembered
monitor selection and automatic observer discovery, requires an explicit
invitation file or Device name, and does not overwrite the saved selection.
It does not erase or reset a named Device's identity, consent or configuration;
use a separate `BA_CLI_HOME` for fully isolated Devices.

Validation: seven iOS TCP/output regression checks pass, including fresh-ACK
recovery, missing-ACK refusal and old-binding EOF refusal. The two Swift
output/session sources type-check against iPhoneOS 27.1 for arm64/iOS 17.
Native iPhone runtime preparation passes with zero unresolved core imports. Six
focused CLI checks and the public CLI Session-memory integration check pass,
including restart/rejoin, opt-out, retained identity, Forget and explicit Join.
The live Inspector was stopped by its exact name; user Devices were not
stopped or reconfigured. The user's current Session was remembered for CLI
monitoring. Full app rebuild/deployment and physical playback remain user checks.

## Apple runtime packaging dependency fix — 2026-11-18

Reproduced the iPhone build failure in `check-runtime-calls.escript`: the new
core `ba_windows_device:boot/0` imported `ba_device_web_cli:main/0`, but native
Apple runtimes do not bundle DeviceWeb. Moved Windows Web startup to
`ba_device_web_cli:windows_main/0` and updated its PowerShell launcher. The
shared Windows binding keeps `configure/1`, used by both native and Web hosts;
the core no longer depends on the optional Web service. Import checks remain
unchanged.

Validation: core and DeviceWeb compile; full native iPhone runtime preparation
passes with 110 core modules, 800 unique imports and zero unresolved calls.
The initial sandboxed preparation could not read macOS public trust anchors;
the rerun with host certificate access passed. Full Mac/iPhone app builds,
Windows launcher execution and physical playback were not performed.

## Windows Web audio, moderation and Settings — 2026-11-18

Windows native and source Web launches now share `ba_windows_device` binding
setup. The browser launcher selects Windows audio automation, reuses the built
WASAPI capture/output helpers and loads the prepared Windows transport/Elixir
libraries. It keeps its own existing DPAPI identity and Web label; native
Credential Manager identity/leases are unchanged. Build Windows once before
starting Web, or supply BA_WINDOWS_AUDIO_HELPER_DIR. No separate browser audio
implementation was introduced.

Settings now uses **Can moderate**, a switch matching Admin and On air. The
existing `end_session` wire privilege permits individual kicks and Session End;
it does not grant privilege-management rights. A live kick uses the existing
signed, paired End message addressed only to its target, so even an Admin can
be kicked and moderation continues without an Admin online. Present grant
holders can additionally record removal in signed membership policy, including
for an offline target. Persistently recording an offline removal still needs a
grant holder; moderation itself never receives policy-signing authority.

The Settings audio-diagnostics fieldset and its renderer are removed. The
moderator-request policy is last on the page. Existing CLI diagnostics and
calibration consent are retained.

Validation: Windows package build with --test passed (6 DeviceWeb + 32 frontend
checks), 12 focused core checks passed, and 7 isolated headless Chromium
scenarios passed. The real Web launcher smoke test captured WASAPI frames in a
private local Session, reported speaker ready and stopped its own process tree;
it used no microphone or public Session. A four-Device local integration check
confirmed ordinary Devices cannot kick, a moderator cannot grant privileges,
can kick another Device and the Admin, and can continue kicking afterward.
The same regression subsequently passed through the public CLI with a private
CLI home and four audio-disabled Devices; all test Devices were stopped by
their exact names before the temporary home was removed.
Speaker-ready and capture counters do not qualify acoustic playback. Rebuild
and restart apps to load these source changes; Mac/iPhone qualification remains
pending on the Mac machine.

## Ask consent procedure and inspection by calibration — 2026-11-18

- "Ask" now asks: `ba_device_config:request/2` records one pending request per
  requester for a protected use (Device ID or `local`), shown in the Requests
  panel; `answer_consent` Allow turns the use on, Decline is remembered until the
  policy changes; No refuses. Covers Recording (mic button), Playback (speaker
  button) and calibration.
- Audio meters/analysis switches removed: inspection follows Calibrate speaker /
  Calibrate microphone. A remote `monitor --metrics` read raises a calibration
  request on Ask. e2e: inspector asked, each Device approved, validated, then
  each Device turned calibration off locally.
- Windows home page shows `Version 0.<OpenSound commit count>` like macOS/iOS.

## Windows capture — 2026-11-18

- `ba_windows_input` + WASAPI helper `audio_capture.cpp`: microphone (48 kHz
  mono) and ON AIR system audio via process loopback excluding this VM's tree.
  QPC capture time per packet from the helper's own frame count (raw WASAPI
  stamps jitter ~1 frame and caused overlapping-packet drops; device position is
  unusable for process loopback). Clock mapping +/-51-102 us.
- e2e (`--windows-capture`): 4 s steady, exactly 192,000 frames published and
  played contiguously on a second Device, 0 late, 0 dropped, confirmed stop;
  microphone 3/3, system audio 4/5 (the failure was a 66 ms receiver mixer stall
  at the 50 ms lead). Capture is unavailable (greyed) only without the helper.

## Live iPhone inspection — 2026-11-18

User confirmed iOS 26.6.1 and OpenSound foregrounded. Defer ON AIR system-audio
capture on that release; do not add a duplicate capture implementation. Speaker
playback remains a separate supported path.

Joined the supplied live Session using an independent audio-disabled Windows
Inspector. The managed CLI correctly reported macOS-only launch support; an
isolated launcher used the existing public Device API monitor implementation
instead. Both observer runs left the Session and stopped; no user Device was
stopped or reconfigured, and no capture/playback was enabled.

Twenty follow-up samples read the native Mac, Windows Web and Mac Web Devices.
One member, ID prefix `0C15DC65`, stayed disconnected/connecting and provided no
capabilities. Its identity as the iPhone still needs user confirmation; saved
membership is not live connectivity. The native Mac captured two Sources but
reported zero open media transports; system-output samples were silent (-96
dBFS). Historical setup_timeout/invalid_control_or_attempt failures were present
but did not increase during observation. These samples do not establish the
iPhone's native output state. Verify its Session and self Device ID next, then
inspect routing/presence or native counters as indicated by that result.

## Windows mixer and iPhone ON AIR investigation — 2026-11-18

Ran the complete original 54-scenario inventory: 11 passed, 19 failed,
24 unavailable. Fixed Windows bundled-tool discovery, Mix/rebar invocation,
inventory path normalization and Windows audio transport lookup. Added the
headless Chromium regression to the inventory (now 55 scenarios). Reception
ExUnit subsequently passed four checks; runner checks pass.

Reproduced a real audio drain-rate failure: 250 packets received but only
2,816 output frames submitted. The mixer now drains bounded batches of up to
16 blocks within a 50-ms submission window. Absolute presentation targets,
Session Response time, consent and per-block authorization checks remain.
The monitored five-second/150-ms case passed twice after the final change:
250 packets, 240,000 frames, no drops/gaps/late output. The 125-second two-source
renewal case passed 6,250 packets/source and 6,000,000 mixed frames, with no
drops/gaps/late output and verified final revocation. Nineteen focused Erlang
checks, 29 Node checks and six real headless Chromium scenarios passed.

ON AIR previously disabled itself with a Mac-specific hover hint when iOS
reported capture unavailable. A tap now opens the native availability reason;
permission/cancellation/start errors also open a visible dialog. The current
system capture implementation requires iOS 27; this is independent of playback.

The complete suite remains failing/incomplete. Final audio rerun: 3 passed,
5 failed, 1 unavailable. Maximum-delay playback still had 12 dropped blocks
and a gap; receiver-restart timing, offset/privilege expectations and the
authorization-expiry fault test also failed. Several general tests are Unix-
specific or refer to retired Windows wx behavior; others need investigation.
See [full report](WINDOWS-AUDIO-2026-11-18.md) and its saved JSON report paths.
No physical iPhone was observed, rebuilt or deployed from Windows. Its exact
playback failure remains unconfirmed; sync both checkouts and rebuild on Mac,
then inspect the live native output/clock/consent counters and OS version.

## iOS diagnostics compilation repair — 2026-11-18

Corrected the new output diagnostics call from nonexistent `AVAudioSession.shared`
to Apple's `AVAudioSession.sharedInstance()`. Both IOSAudioOutput.swift and
IOSAudioSession.swift now pass Swift type-checking against the installed iPhoneOS
27.1 SDK, targeting arm64/iOS 17 with the real ba_beam.h bridge header. Earlier
syntax-only parsing could not detect this API mistake. Full Xcode app build and
physical playback remain user checks; no deployment was performed.

## Switchable diagnostics and monitored end-to-end test — 2026-11-18

Implemented Device-wide persistent meter/analysis settings through public
`audio_diagnostics` API, local shared Settings UI and authenticated remote
monitor configuration. A supervised observer caches observations independently
of automation. Received and submitted-output meters are distinct. Optional iOS
native summaries report scheduling/completion/queue/rejections, engine/player,
route/volume, rate/channels/latency, accepted-target lead bounds and mapping RTT.
Erlang owns meters/policy; native callbacks update bounded counters only.
Analysis includes 16 coded recent failures. OFF preserves audio consent and
mandatory counters; no PCM or credentials are sent through diagnostics.

The single-source E2E attaches an independent audio-disabled Inspector and uses
normal signed monitoring replies to validate packet/frame totals, both meter
stages, clocks/Response time and local/remote switches. During implementation,
it caught an array-rejection mismatch in the signed protocol and a non-JSON
internal trace representation; both are fixed and covered by regressions.
The test harness now drains child stderr with a bounded in-memory tail rather
than risking pipe backpressure, and reports runtime exit on request timeout.

Final validation: 65 focused Erlang tests pass (diagnostic projection/limits,
protocol authentication/replay/round-trip, iOS TCP binding and supervision/jobs).
Two new frontend checks and the public generic CLI API integration check pass.
Core compiles; Swift syntax and frontend JS syntax checks pass. The final full
five-second E2E passes: 250/250 packets, 240,000 output frames, no gap/drop/late
output, both clocks synchronized, Response time 150 ms, renewal continuity and
buffer revocation. Test output is explicitly tagged `test_sink`; its accepted
frames are not native/physical playback evidence. Earlier intermittent Mixer
handoff misses are not declared repaired by this pass.

Not done: full test inventory, Windows execution/build, iOS compilation/deployment,
visual acceptance or live iPhone listening. The original iPhone silence still
needs a live run with the new measurements. No user app/Reception restart or
live Session changes were made. Changes are local and uncommitted in both repos.
See the Windows handoff at the top of PLAN.md. Inspection privacy remains a
recorded requirement, separate from the implemented diagnostic switches.


## Run Tests.command includes the automated inventory — 2026-11-18

Replaced the four-suite shell list with a shared core Python catalog/runner;
the product launcher forwards arguments and its existing exit status/Return
prompt. Discovery includes EUnit projects (including DeviceWeb and legacy
Reception), ExUnit, both Swift packages, frontend Node tests, standalone Python
checks/experiments and test escripts. Existing Device/Session audio scenarios and
production clock cadence are explicitly enumerated. Inventory is 54 entries.

Execution is sequential, continues after failures, reports every selected case,
and writes a JSON summary under ignored core builds/test-results. Missing builds,
dependencies and wrong-platform cases are UNAVAILABLE with a reason. Exit codes
are 0 for a fully passing selection, 1 for any failure, 2 for otherwise incomplete;
partial selections never claim all tests passed. There are no invented iPhone
hardware tests, and Windows tests cannot run on this Mac.

Validation: the actual Run Tests.command --list path inventories 54/54 without
execution. Two runner tests pass, checking coverage and a real subprocess chain
that fails, encounters an unavailable prerequisite, and still executes a later
passing test, including summary exit codes. A real launcher-selected five-second
end-to-end run passed 250/250 packets, all clock/150-ms checks, 240,000 frames,
and revocation. This single pass does not erase earlier intermittent deadline
failures. Full cross-platform/54-scenario execution was not performed; the
launcher is ready for the user's full run. Shell/Python syntax and diff checks
pass. The core default profile compiles before EUnit/integration so standalone
scripts use current modules; project caches remain under core builds/.

## Device/Session end-to-end test name — 2026-11-18

The canonical runner is `tests/control/device-session-e2e.py`, reflecting
Session joining, privileges, master/follower clocks, shared response time and
audio delivery/output. Repository references are updated. This rename changes
no test behavior or known failures; Python syntax and references were checked.


## Backend end-to-end clock and Session policy assertions — 2026-11-18

Renamed the test `device-session-e2e.py` and updated references. The two-Device
scenario now supports `--ephemeral`: contact/group invitations, not a different
Session runtime. Renewal mode returns before the later full lifecycle scenario.

Checks before transmission, every second during, and after drain now assert:
sender hosts a ready master with an upstream anchor; receiver is fully filtered
and fresh; both share the same master instance/timeline; their mapped UTC is
within a bracketed 5 ms tolerance of the fixture host's system UTC. This does
not prove zero error or externally verified UTC. The reference needs no follower
filtering. Added matching ready Response time assertions on both Devices;
the canonical test and two-Device default use 150 ms.

The first stricter ephemeral run passed clock and all 250-packet delivery checks
but lost 512 rendered frames at 150 ms (two missed targets); the 1,000 ms
comparison lost 256 frames (one missed target). Rendered values were correct,
with one output gap in each run. Earlier passing runs do not prove reliability;
no lossless assertion was weakened. The final explicit-150-ms run also passed
all clock/policy and 250-packet assertions, then failed with two missed targets
and 239,488/240,000 rendered frames. Native capture/speakers remain outside
this test.

## Exact five-second two-Device audio baseline — 2026-11-18

The old audio regression was not currently passing: its explicit peer connect
collided with automatic admission, response-time writes relied on obsolete
`offset_write` authorization, and receiver consent was not enabled. Its synthetic
capture input also defaulted to `legacy_capture`, which the secure profile denies.
Updated the fixture to use automatic control connection, the authorized sender
for Response time edits, explicit Device API speaker/ON AIR consent and the
appropriate broadcast/microphone input permission. No production gates changed.

Added `--single-source` to the existing renewal scenario: exactly two independent
Devices create/join via local Reception, one sends known synthetic PCM for five
seconds over real WebRTC, and the other uses the production Mixer with a test
output binding. Added exact per-transport sent/received packet deltas and
rejection checks alongside existing frame/value/target/queue assertions.

Both 1,000 ms and normal 150 ms runs passed: 250 packets sent and received,
240,000 frames, no rejected packets, gaps, Mixer drops or late sink writes.
Transport/publication identities remained stable through shortened lease renewal;
the final receiver revocation prevented a separately queued future buffer playing.
All temporary runtimes/Reception were cleaned up. Clock warmup uses three samples
at 250 ms and leases are four seconds; production defaults are unchanged.
No native audio hardware, iPhone, live Session or public-CLI-only playback test.
The longer three-Device/Opus/lifecycle scenarios were not fully rerun.

## Latest handoff after user Run Both — 2026-11-17

The network-hint repair is now running on the user's devices. iPhone instance
781EB6CB reported two open Media Sessions and live received levels at 21:14:27
Helsinki while reacquiring after `sample_gap` (7/20, reset count 3). At 21:16:19,
the same instance was synchronized at 20/20, with two active/mix-ready streams,
21 queued blocks and 8,275 rendered blocks. Reset count remained 3, with no
pending native stop. The user reports the volume buttons now control media
volume. This is positive output-lifecycle evidence, not listening/quality
acceptance. Native late-buffer failures were 2,252; Mixer also reported 149 late
packets, 52 missed targets and 56 overlaps. The remaining timing issue is open.

The monitor's master-clock N/A was traced through the public CLI to the old
managed Web Device 1D354C22, whose local clock snapshot has neither
`master_clock` nor reset-diagnostic fields. Native Run Both does not restart
that independent VM. The native Mac source is BD29A553 and the iPhone 781EB6CB;
neither needs to be stopped to update the Web monitor. Next manual step: stop
only the named Web Device (`scripts/cli/beamaudio stop device --devicename OpenSound`),
then reopen Start Web UI.command so it reloads current core code with the same
saved identity. This restart was not performed by the agent. Then verify the
master UTC/age display and capture native target-lead logs without attaching a
debugger. No separate Inspector joined this investigation.

Current source validation remains 32 passing focused tests. Clock Manager,
ON AIR master placement/retention and approximately 30-second pushed updates
are recorded requirements for the next increment, not implemented features.

## Network hints interrupted playback; monitor shows master UTC — 2026-11-17

The user rebuilt/ran the diagnostic code. At 20:58:49 Helsinki, iPhone instance
17ECB4C5 reported reset reason `network_changed`, count 4 and 8/20 samples.
Following another user-heard burst, at 21:02:08 it had 232 rendered blocks,
four native late-buffer drops, reset count 8, filter 2/20, holdover and no Mixer
streams or open Media Sessions. It was not suspended and had no pending native
stop. This confirms the network hint handler caused reacquisition; NWPath
equality alone did not prevent it. Mac capture continued throughout.

Network hints now bring forward the existing discovery poll without clearing
the filter, closing media or moving the resume fence. The control owner repairs
missing connections; authenticated leases and normal sample freshness still
stop invalid/stale work. Explicit resume retains its fresh-sample requirement.
A regression covers repeated hints during acquisition and active playback,
unchanged media state and the subsequent discovery refresh.

The CLI/embedded monitor prints the master's UTC value, Device and sample age
without requiring `--metrics`; stale readings are labelled. A local master
reports current mapped UTC. A follower exposes the last authenticated master's
`t3` reading before its own filter fills, without presenting a local estimate as
the master's report. A changed provider cannot inherit an old provider's sample.
JSON stores full UTC nanoseconds as a decimal string under `clock.master_clock`.
No new time packet, polling path or dependency was added.

Validation: 32 focused monitor, clock, network-event, diagnostic, native-output
and subscription tests pass. Added checks cover UTC rendering, age/staleness,
missing samples, local-master values and pre-acquisition follower readings.
No agent-run native build or deployment. The user subsequently ran Both; the
latest handoff above records the result and the old Web monitor backend.

Recorded the user's clock design: a Manager maintains one master on an ON AIR
Device, retaining it while that broadcaster continues; several ON AIR Devices
are allowed. Reuse existing synchronization and OTP lifecycle/delivery, with
about 30-second distribution. Manager/placement/push changes are not implemented
here; existing `on_air` settings-edit permission is confirmed.

## iPhone bursts followed by clock reacquisition — 2026-11-17

The user ran the prior output repair, but reported silence and volume buttons
controlling the ringer. CLI inspection through the existing Web Device showed
zero Mixer output while the iPhone clock was acquiring; `speaker: ready` means
the capability is available, not proof of an active native audio session.
At 20:46:42 Helsinki, following a user-heard burst, instance 5DDA4DA3 had rendered
182 blocks, counted eight native late-buffer rejections, and returned to clock
holdover with filter 1/20 and an empty Mixer. There was no output socket failure
or pending stop. After relaunch, instance 743B3362 repeated the pattern: at
20:53:28 it had rendered 141 blocks, one native late rejection, and again had
filter 1/20, holdover and no Mixer streams. Mac capture remained active.

Read-only debugger attachment was attempted to inspect the native route, but
the expression ran before asynchronous attachment completed and LLDB exited.
The user reported the app stopping at that time. Process inspection confirmed
exit; no OpenSound crash report was present. The debugger is the likely cause,
not a confirmed application crash. The existing app was relaunched through
devicectl without rebuilding or changing identity/settings. No further attach
attempt was made. Saved identity was confirmed through the CLI after relaunch.

Added bounded clock reset reason/count metrics and tags for explicit resync,
resume, network changes, reference changes, sample gaps, and missing time
permission. An empty filter preserves the reason that cleared it when the next
sample arrives. Added receiver suspension/active/mix-ready counts. Fixed
`transport.sessions` to count actual worker status rows instead of all saved
subscriptions, and added `transport.open`. None proves physical speaker output.
Source review found iOS unconditionally resynced after every subsequent usable
NWPath notification; it now compares NWPath values and ignores unchanged paths.
Whether duplicate notifications caused the live resets remains unproven.

Validation: 18 focused clock, diagnostic, iOS-binding and restore EUnit tests
pass; iOS runtime Swift parsing and diff whitespace checks pass. NWPath's
Equatable conformance was verified in the installed iPhone SDK. No new full
native build or deployment. The user has been asked to rebuild/Run the iPhone
so CLI inspection can identify the actual reset trigger. Sustained playback
and native route/session state remain unverified.

## iPhone native rejection and dead output handle — 2026-11-17

Inspected through the existing managed Web Device's public `call device` /
`monitor` API; no new participant or audio-setting changes. Mac capture stayed
active with fresh nonzero levels and Web playback disabled. iPhone instance
E46AC51F stayed at 92 rendered blocks between 20:25:09 and 20:30:14 Helsinki,
while output-write failures rose from 2 to 13. At up to 256 frames per block and
48 kHz, 92 blocks represent about 0.49 seconds, consistent with the user's burst,
not a physical playback measurement. After the user's restart, instance BFA6B12B
rendered 23 blocks, then reported a closure and two write failures by 20:34:01.

Xcode's existing native console reported a late/out-of-bounds presentation target
(the old error combines both cases). Source review confirms rejection threw out
of the output loop and closed TCP. `close_confirmed` retained the handle without
a stop ACK, while `open_permitted` treated it as usable, repeatedly writing to
the dead socket. The Mixer hands off within 20 ms of the native target; local
TCP batching is a plausible contributor, not a measured cause of the rejection.
Clock filters also reset into acquiring/holdover; their trigger remains unknown.
`transport.sessions` counts subscription rows even without an open worker, so
was not taken as proof of flowing media.

iOS now reports late targets, out-of-bounds targets and queue exhaustion as
individual buffer rejections. Erlang counts `native_late_packet`,
`native_target_out_of_bounds` or `native_output_queue_full`, rearms active-once
TCP, and continues later targets on the same output. No target is changed. The
native log includes target lead in milliseconds; both output TCP endpoints use
NODELAY. A real closure with unconfirmed stop now blocks stale-handle reuse and
exposes `mixer.output_stop_pending` in CLI metrics. EOF still is not a stop ACK.

Validation: 20 focused EUnit tests pass, including four new real Mixer/iOS Erlang
binding TCP tests and existing CLI isolation, native-stop, consent-revocation
and diagnostic tests. Checks cover repeated rejection events, subsequent PCM
on the same socket, exact converted targets/PCM, NODELAY, acknowledged stop and
blocked reuse after EOF. Swift typechecking against the physical-iOS SDK passes.
The sandbox initially blocked loopback/`ps`; checks passed with those enabled.
No full app build, installation, audio recording or listening test. The running
iPhone has the previous code; user-led Xcode Run/listening is next.

## Generic CLI pass-through for public Device commands — 2026-11-17

Added `beamaudio get methods` and `beamaudio call device --devicename NAME
--request JSON`. Omitting `--request` reads one UTF-8 JSON object through EOF,
so scripts can pipe or redirect a private request file. The method registry is
in `ba_device_api:methods/0`; app-facing methods reuse `client_methods/0`, with
owner-local configuration, diagnostics and host lifecycle commands added.
No per-operation CLI parameter parser is needed. Existing convenience commands
remain, as do the separate local process creation/stop/kill operations.

The adapter passes named fields, types, scope IDs and request/revision IDs
unchanged to the existing Device API over its instance-checked local socket.
Argument validation, consent and privileges stay in Erlang. Non-public method
names and supplied instance credentials are rejected; this does not expose
arbitrary module/function application or a new remote-control protocol.

Validation: core compilation, CLI help and `cli-api-smoke.py` pass. The smoke
uses only the public executable with one idle temporary Device: discovery with
no side effects, JSON/stdin/Unicode/types, real Session scope routing, rejected
invalid input and Device API errors reaching the caller. No Reception, audio
hardware, UI, live Device changes or native app rebuild. AGENTS.md introduces
the generic path alongside monitor/inspect.

## Session response time in UI and monitor — 2026-11-17

New Session clock policies and frontend preview/fallbacks now default to 150 ms.
Saved response times are retained. The former Automatic/custom-number control
is six native radio choices: Automatic, 50ms, 150ms, 300ms, 800ms and 2s.
Automatic is always disabled, with a visible "Not implemented" hint and native
tooltip. The existing `grant`/`on_air` editing boundary is unchanged. Older
custom values remain visible in the status text without silently rounding them.
Renamed the displayed Settings profile Tight to Strict, including introduction
text. Its existing behavior, saved `tight` key and blue colour are unchanged.

The monitor prints `Response time: ... ms` from its existing shared clock
snapshot, including "not ready" or N/A where appropriate, without `--metrics`.
JSON already carries the policy under `clock.offset_policy`.

Validation: 15 focused clock/monitor EUnit tests and 22 frontend state tests pass;
frontend JavaScript syntax is checked. The public-CLI smoke checks 150 ms in
both JSON and console output using disposable Devices and a local Reception.
No automated visual review, audio playback/listening, native bundle build or
live Session change. The suspected timing cause is not yet established.

## Public CLI regression coverage and Forget parity — 2026-11-17

Added `beamaudio forget session --devicename NAME --sessionid ID`, forwarding to
the same `forget_saved_session` Device API as the app. The backend was already
shared, but the public CLI had no command for it. Added `monitor --metrics` to
request the existing opt-in diagnostics in scripted JSON without an interactive
keypress; it enables no audio.

`cli-session-memory-smoke.py` uses only the public executable with two temporary
Devices and a local Reception. Checks: metric JSON while audio is OFF, stable
identity and Session return across restart, Forget staying absent on cold
restart, another Device retaining its Session, and explicit Join remembering it
again. Core compilation and this CLI regression pass. No UI, actual playback,
listening, native rebuild or live Device changes. Existing audio transport tests
use synthetic signals/test sinks; a public-CLI known-tone start/stop/level smoke
remains unwritten. Visual and listening acceptance stay user-led.

## Device identity and forgotten Session persistence — 2026-11-17

Found three running managed Web Devices alongside the native Mac app. The Mac
Web shortcut always used `--next-instance`, so relaunching while a previous
Device remained running created another independent key/state directory. It now
reuses the named Device's existing web endpoint; a fresh start uses that exact
name and fails on an occupied/stale record instead of selecting another key.
An attached launcher does not stop a Device it did not start. Separately,
DeviceWeb's bare `--local-device` used a fresh temporary identity/state directory
when the platform supplied neither; it now requires persistent settings.

Forget previously removed only the contacts entry. Membership observations
could recreate it, and a grant holder's saved return record could rejoin it
after restart. Forget now records an ID-only suppression marker and clears the
return link and cached accepted privilege policy in both the default and named
Session scopes, through the running owner where present. Other Sessions and the
Device key stay intact. Explicit use of a Session link remembers it again.
Leave retains its existing privilege-preserving behavior. Forget is local:
another Device can still supply its accepted signed policy on a later Join;
the creator's inherent privileges follow from its key and the invitation.

Validation: core and DeviceWeb compilation; 13 focused EUnit tests; isolated
launcher checks for reuse, first start and stale-record failure; bare local Web
startup rejects missing persistence before creating a Device. The extended local
restart smoke checks stable identities, forgotten Sessions staying absent,
explicit return and removal of saved delegated privileges. The parallel-Session
smoke also passes: Forget clears a closed named scope and its cached grant while
another Session still exchanges chat; offline rejoin keeps the Device ID and
has no cached grant. Its harness now loads the current `control` build, follows
the returned Session ID and flushes settings before orderly test restarts.
No visual/audio review, native app rebuild, public Reception change or running
Device cleanup.

## Planning handoff to Mac — 2026-11-17

The user approved Reception-based peer discovery, Manager coordination separate
from privileges, and ordinary ("guest") participation on every Join. Joining
an empty Session never creates Admin; administrative authority must come from
an explicit grant rooted in the original creator. Persistent-admin design is
deferred. The accepted requirements, implementation order, live reproduction
and acceptance checks are at the top of PLAN.md. This handoff changes documents
only; the central admission dependency is still unfixed. Both checkout working
trees remain local/uncommitted, with no push or transfer to Mac performed.


## BESTSESSION2 live monitor and stale Admin display — 2026-11-17

Read-only snapshots from the user's current browser and EXE backends confirm
both target 94275F980055429F7368BCCCE0DA59BE, with distinct Device identities.
Both Reception connections are authenticated/error-free, membership is waiting,
privileges are empty, rejected messages are zero and backend Device lists are
empty. A disposable Windows observer ran production ba_cli_monitor:run_local
three times using the supplied invitation (no audio, chat or privilege changes).
Every sample remained discovering/waiting; an explicit Reception lookup of the
invitation admission mailbox returned zero active advertisers. This establishes
an unavailable invitation admission route, not proof of a particular remote
Device being powered off. Current fresh-join code cannot discover/admit the two
waiting Devices to one another without an existing grant-holder introduction.
That centralized admission dependency remains; it was not bypassed or redesigned.

The apparent Admin privileges were a distinct UI error: cached offline rows were
keyed by UI slot only and survived switching from the previously created Session
to this different Session. The row cache is now scoped to the actual Session ID;
the local row derives current privileges from its own backend snapshot, including
while the authenticated member list is still empty. Offline rows remain within
the same Session. No actual privileges/persistence were changed. 27 frontend
tests and four headless browser regression scenarios pass, including the exact
old-Admin -> waiting-Join transition. Web/Windows assets rebuilt.

The diagnostic observer stopped after the bounded check. Its redacted output is
in builds/intermediates/session-monitor/monitor.log; the invitation input was
removed afterwards. Existing user runtimes/Sessions were left running unchanged.


## Shared device-row flicker and invitation routing — 2026-11-17

The oversized black symbols were the ordinary on-air/speaker SVGs briefly
rendered without CSS. OsDevice replaced its entire shadow root, including the
stylesheet link, when state changed; outer Session-row refreshes also replaced
Device elements. The component now creates its DOM/stylesheet once and updates
text, visibility and attributes in place. SVG presentation attributes bound size
and outline rendering even when CSS is delayed or unavailable. Device/Session
row reconciliation patches existing light-DOM nodes, retaining custom elements,
disclosures and focused actions. The stylesheet URL is relative to the module
for bundled hosts as well as HTTP.

Read-only checks of the user's two local backends confirmed distinct Device
identities and distinct Session IDs (7882… and 2FF4…), both Sessions named with
the pasted invitation URL. Both were creators of their own separate Session;
this was not automatic recreation of the invited Session. Existing Sessions,
privileges and persistence were left untouched at the user's request. The opening
dialog now identifies invitation input and switches visibly to Join, retaining
the complete link instead of truncating it to the old 100-character name limit.
Normal names still create through the existing API and backend validation.

Validation: 26 frontend tests pass. An isolated real headless Chromium check
passes 50 rapid state changes with delayed CSS, 80 row updates with CSS returning
503 (stable Device/style/action nodes and keyboard focus), and the actual opening
form sending Join, never Create, for a long invitation. No runtime exceptions.
Windows and Web assets are rebuilt from the shared sources. Existing running
windows require reload/relaunch; existing wrongly named Sessions are not migrated
automatically. No admin-persistence or admission-policy redesign was made.


## Audio catalogue events and clickable Windows build — 2026-11-17

Removed the unconditional five-second peer catalogue query. Sources send
`catalog.changed` on registration, source process exit, pause change and rebound.
Receivers fetch on notification or authenticated peer-up; startup reads the
initial state of established peers once. An in-flight snapshot remembers/coalesces
later changes; bootstrap/peer-up do not duplicate an already-pending read. These
are signed audio-control messages with the same session, identity and replay
checks. Existing wire shapes/domains remain; old publishers need updating to emit
notifications. No Reception change or general Manager request board is included.

32 focused EUnit tests cover idle ticks with no network catalogue reads, initial
state/reconnection, notification coalescing, publication lifecycle, exact wire
shape, signed delivery/replay rejection and existing restore behavior. Local
reconciliation/retry timers, UI sampling and clock/lease maintenance remain;
this is not a claim of an entirely event-driven runtime or physical playback.

OpenSound/Build.cmd is the requested double-click build. All Windows packaging
logic now lives in build.py; Bash and optional PowerShell entries delegate to it.
Verified Build.cmd end to end, Git Bash build/tests, a fresh MSVC launcher and
identity-helper compilation, six DeviceWeb HTTP/API tests, 25 frontend tests and
the packaged Windows local three-Device/restart/concurrent-Session check. User
computer control remains stopped; no new visual or audio hardware test occurred.


## Observed operation and limits

User confirmed chat across Web/Mac/iPhone, automatic rejoining, and audible
microphone output. Same Web processes survived about 18 hours with sleep and
reported internet loss; microphone audio was flowing at inspection. This proves
survival/recovery, not continuous overnight playback. No recent chat crash notices
were present. TLS failures preceded Reception starting again; reconnection worked.

Audio still reports overlapping packets, missed targets and output closures.
iPhone microphone capture has exceeded binding limits. System capture awaits
Chef authorization on Guest Devices. Counters lack event timestamps. Windows
Web audio integration and DPAPI behavior require Windows validation.

The cleaned Web UI has Audio switches only; Devices holds Session participants
above expandable saved groups. The persistent header shows Session and OS Device
names, without repeating page titles or displaying a preview banner. Automatic
invitation inbox delivery and drag-to-invite remain deferred. Existing Invite creates a link for manual sharing.

## Verification for the web cleanup

Frontend: 14 checks pass. DeviceWeb HTTP: 7 checks pass. Focused core role,
snapshot and protocol checks: 37 pass; OS-label/snapshot/lifecycle checks: 10 pass.
The full EUnit run encountered a shared-process setup collision (12 cancelled);
separate job/handler checks pass (18). A disposable three-Device check passes
repeated Chef requests, grant/clear/re-request, ownership and clock lifecycle.
Browser preview checks cover chat draft clearing, consolidated settings, no preview
banner, Audio/Devices separation and the compact header. See component READMEs for commands.
No native app installation, production audio session mutation or Reception
redeployment is included in that cleanup.

## Latest web refinement checks

Removed the remaining Audio heading, changed the composer placeholder to
Message everyone in this session, and replaced Undo/Redo glyphs with vector
curved arrows. Status sits beside the Session/device identity instead of inside
the toolbox. Saved devices is the sole lower-list heading.

New Sessions default to 300 ms; saved values are preserved. Local clock edits
and authenticated remote edits now require Chef or Owner. Clock hosting or an
old offset_write permission alone does not grant editing. Owner-only Destroy
remains enforced. Focused core checks: 45 pass; frontend checks: 16 pass. The
three-Device/two-Reception clock check confirms Chef edits propagate to all peers,
Guests are denied and revision conflict/recovery behavior remains intact.

Empty groups are supported in both UI and backend. Add to group is available in
Device menus; group membership was verified inline in the browser preview.
Drag-to-group handlers are implemented, but native drag automation did not confirm
the gesture. Role-colored initials supplement the existing role badges. No running
user Device, native application or public Reception was restarted for this work.

## Parallel web Sessions and Device labels

The web app now has browser-style Session tabs, an Add tab + control, and
OpenSound branding on the same top row. Closing a tab performs Leave, never
Destroy. Switching tabs keeps each view, draft and runtime alive. Invite uses an
envelope icon in the Session toolbox.

A Device-owned Session manager starts one local OTP supervision tree per added
Session. Term-named registrations and per-Session ETS/files separate membership,
clock, chat, consent/history and media workers. All Sessions share the Device
signing key, saved contacts and one authenticated Reception socket per URL.
Mailbox routing multiplexes Session messages locally; Reception is unchanged.
Existing default-Session state stays compatible. Owner return uses the saved
Session state; closed tabs remain closed after restart, while open tabs restore.
Display metadata now includes the type and OS name, such as Mac | BC-CG69… or
iPhone | Paavo’s iPhone. Display names do not replace cryptographic identity.

Critical checks: core and DeviceWeb compilation; frontend syntax and 14 state
checks; a local two-Device/two-Session Reception check passed shared identity and
socket use, isolated chat/consent, independent close, Owner return and restoration
after full shutdown. Both two-added-Session and default-plus-added-Session cases
passed. Device-type label checks: 2 pass; HTTP boundary and tab command checks:
7 pass. No automated visual review, native installation, public Reception change
or listening/timing qualification was performed. Concurrent physical audio and
manual UI acceptance remain unverified.

## Device consent security — first implementation slice

The agreed plan now prioritizes Device-owned enforcement before choppy playback
repair, with OS-isolation feasibility separate and no terminology refactor.

`ba_device_config` now has one Device-wide owner, shared by Session trees and
stored only at the Device root. Playback/Record/Calibrate/delegated-DSP grants
start OFF on startup or owner-process restart; previous saved grants/history are
not restored. History cannot re-enable a revoked permission; that requires an
explicit local change. Current-profile defaults no longer enable Playback.
Changes notify all Session Handlers. Join no longer copies configuration between
Session scopes. System-audio broadcast intent is held separately by each Session
and resets on its Leave/shutdown, rather than becoming a Device-wide switch.

Validation: seven existing configuration tests pass; one new focused multi-Session
security test passes shared-owner identity, cross-Session grant/revocation
visibility, separate broadcast intent, close independence, history protection and
fail-closed permission-owner restart. This verifies state semantics only. The
existing legacy profile preserves its established persisted configuration behavior.

NOT COMPLETE / NOT DEPLOYED: existing media reconciliation is still asynchronous;
no synchronous stop/flush acknowledgement, complete native execution gate, DSP-job
gate or OS isolation has been added. Device grants are a ceiling in the target
architecture; audit and separate per-Session operation initiation before claiming
that enabling a grant does not itself start work across Sessions. Local grant API
caller authorization also remains to be audited. Do not claim consent security is
complete or deploy this slice as a verified security boundary. No native app build,
installation, Reception deployment or live Session mutation was performed here.

## Execution-path audit and first execution gates

Added docs/CONSENT_ENFORCEMENT.md with resource paths, covered checks and explicit
remaining bypass/race/acknowledgement work. The Device owner publishes a protected,
read-only permission view; missing owner/view denies. Added current-profile gates
at Mac/iOS PCM open/write, mixer enable/render, native engine open/play/schedule,
Mac/iOS capture startup/callbacks/shared publication, Opus comparison startup/data,
Windows capture startup, and delegated test-worker admission/startup. Existing
legacy-profile behavior is intentionally not a security guarantee.

18 focused tests pass, covering Device-wide state, history/restart safety, denied
resource calls before side effects, late capture blocks and worker admission.
Compilation and diff checks pass. No native rebuild/deployment or live Session
was changed. Synchronous native stop/flush, queued-work fencing and independent
native/OS enforcement are STILL INCOMPLETE; do not describe the settings reply as
proof that all hardware/delegated work has stopped. The next implementation is
that acknowledged revocation barrier, not playback-quality tuning.


## Default audio revocation barrier — resume checkpoint

Implemented generation fencing and a Device-wide OTP pg executor registry. OFF
publishes denial first, waits for registered executors, and requires native stop
ACKs for default Mac/iOS PCM playback and microphone capture. Timeout/failed ACK
keeps permission OFF with pending confirmation and blocks regrant; losing a failed
executor is not success. Queued PCM and capture callbacks cannot regain validity
after OFF/ON. Registry replacement invalidates old grants/handles. The installed
test worker acknowledges termination; real delegated DSP is not implemented.
Autonomous native playback is blocked in the current profile pending its stop
protocol. UI snapshots show OFF/pending even when the command reports failure.

Validation: 26 focused Erlang tests and 14 frontend state tests pass. Mac Swift
output, Objective-C++ capture and iOS Swift audio sources pass source checks. No
app build/install, live Session mutation, Reception deployment or real hardware
stop/tail validation. Matching native helpers need rebuilding before use. Earlier
entries describe preceding slices; this entry supersedes their no-ACK status.

Next: per-Session broadcast OFF/role-loss acknowledgements, native crash/restart
recovery, remaining local grant caller audit and optional backend paths. Security
is still incomplete; OS isolation and physical stop guarantees are not proven.
See CONSENT_ENFORCEMENT.md. Manual additions at the end of PLAN.md are preserved.

## 2026-11-20 — shared request approval cleanup

Rights and resource approvals now enter `ba_device_config:request/2` through
`ba_device_request:approve/2`. Removed the separate rights-policy decision and
resource fast path there. One settings owner evaluates approval on each request;
protected resources still require installed consent, including during stop
barriers. Pending rights remain on the signed board and resource requests in
Device configuration; requester-held signed grants remain unfinished.
Documented audio stream control and the shared backend/memory contract for
CLI, Inspector and web UI. No identity stores were merged.

Validation: 184 core EUnit tests pass, including new coverage for Always/Ask/No
across speaker and both rights categories, automation override separation and
invalid requests. No native app build, deployment or live audio test in this pass.


## 2026-11-20 — Windows all-tests launcher and baseline

Added OpenSound's top-level `Run Tests.cmd`: it invokes the same core Python
catalog as `Run Tests.command`, forwards arguments and preserves exit status.
`OPENSOUND_TEST_NO_PAUSE=1` disables the closing pause. No duplicate test catalog.
Prepared repository-local Reception dependencies and a production release.

Ran all 35 registered suites through the Windows launcher: **17 passed,
8 failed, 10 unavailable (macOS-only)**. Core EUnit: 184 passing; DeviceWeb:
6; Reception ExUnit: 4. Web Node/browser, saved-session rejoin, release boot,
moderation, privileges, restart and both clock variants passed.
Full machine-readable report: `builds/test-results/20261120-133408/summary.json`;
console log: `builds/intermediates/all-tests-windows.log`.

Failures to triage before claiming a clean integration baseline:

| Suite | Observed failure |
| --- | --- |
| Windows shared web | Version stamp caused a false asset mismatch; corrected comparison. Retest passes discovery/chat/restart, then times out waiting for all three Devices after both original endpoints restart. |
| Crash/chat | Test reads removed `sessions` snapshot field. |
| Device label | Wait for policy revision >= 3 times out. |
| Parallel sessions | `create_session` response times out. |
| Session control | Authorized-link/capabilities convergence times out. |
| Membership | Read-after-policy-change result differs from expected `forbidden`. |
| Peer admission | Test expects `/v5?` invitation instead of compact format. |
| Reconnect | Test requires POSIX mode 0600 on Windows. |

Windows smoke retest: `builds/test-results/20261120-134226/summary.json`, log
`builds/intermediates/shared-web-retest.log`. It still fails, so aggregate counts
are unchanged. Failures include stale assertions and unresolved behavior; they
are not all confirmed product defects. Apple tests were not executed here.

## 2026-11-21 — saved Devices removed; Kick is not Ban

- Saved Devices, custom groups, Add to group, drag-to-group and invite-a-saved-
  Device are gone from the UI, the preview, the Device API (`save_contact`,
  `put_contact`, `contact_from_invitation`, `delete_contact`, `put_group`,
  `delete_group`, `list_contacts`, `invite` with a selection) and the test
  probe. A Device remembers Sessions and their invitation links, plus the last
  name seen for each Device a remembered Session lists (`contacts.names`,
  pruned when a Session is forgotten). Stored saved-Device names migrate into
  that cache; groups are dropped. Reaching many installed Devices belongs to a
  separate, not-yet-designed installation layer.
- Kick (`revoke/1` by a grant holder) drops the Device from `members` and sends
  it `ended`; it no longer adds it to the policy's `removed` list, so the
  invitation link admits it again. `removed` stays in the signed statement for
  Ban, which is not implemented.
- Verified: 50 EUnit tests in the touched modules (incl. new `kick_is_not_ban`),
  38 WebApp Node tests and the headless browser Devices test. Not run: the
  membership and reconnect smoke tests (updated for the new Kick) need the
  Reception service compiled. The full EUnit run is blocked by an unrelated
  syntax error in `ba_audio_catalog_events_tests.erl` (`Key=<<"music">>`).

## 2026-11-21 — Devices page holds the controls; three-state buttons; play/pause

- The Devices page now runs: mic, speaker, ON AIR; Sessions; Response time
  (moved from Settings); Previous, Play/pause, Next. The top bar keeps only the
  requests bell and the Session selector.
- Mic, speaker and ON AIR show their real state as disabled (greyed), closed
  (no colour) or open (red for all three; the speaker was green). While heading
  elsewhere the outer edge blinks in the target state's colour (red to open,
  plain to close, grey to disable). New cases: stopping ON AIR or the mic shows
  the open fill with a closing edge; a Settings change being confirmed shows a
  grey edge. Pressing never disables.
- Playback controls ask the Device broadcasting system audio in the current
  Session. New `playpause` direction in `ba_playback_control`, the engine
  command and the macOS Music adapter (resuming needs only a running
  broadcast, since paused Music is on no output). Music's playing state is not
  reported, so Play/pause is a one-shot toggle.
- Verified: 38 WebApp Node tests, the headless browser test, 44 EUnit tests
  (incl. new `playback_directions_test`), and a clang syntax check of the
  engine and macOS shell. Not built or run: the native engine; Play/pause on a
  real Mac with Music; the new layout has not been looked at.

## 2026-11-21 — iPhone ON AIR through a system broadcast; floating controls

- iPhone system audio: a ReplayKit broadcast upload extension
  (`src/Audio/adapters/iOS/BroadcastExtension/BASystemAudioHandler.m`) keeps only
  other apps' audio, converts it with AVAudioConverter to 48 kHz stereo float
  and writes it to a ring in the app group container
  (`ba_system_audio_ring.h`). The iPhone engine's new "system" capture reads it
  from a silent RemoteIO output (which also keeps the app alive in the
  background) with a mixable audio session, so Music keeps playing. ON AIR opens
  the iOS broadcast sheet (`SystemAudioBroadcast.swift`, through a new
  `DeviceRuntime.prepare` hook); the broadcast ending turns ON AIR off; going off
  air ends the broadcast. A saved ON AIR does not resume after a restart, since
  iOS needs the person to start the broadcast. Xcode: new `OpenSoundBroadcast`
  extension target, app group `group.org.opensound.beamaudio.ios.prototype`.
- Corrected layout: mic, speaker and ON AIR float at the top centre; playback
  floats above the bottom row as one swipeable card per on-air source and on
  that Device's row; Response time is inside each Session.
- Devices announce `playback_control` (always or ask) in capabilities. This is
  a new optional key: older builds reject the capability message while a Mac
  broadcasts, so update every Device. Peers read capabilities once per
  connection, so a broadcaster's later change shows after reconnecting.
- Chat appends new messages in time order a few per frame instead of
  rebuilding the list on every refresh.
- Verified: unsigned device build of the iOS app with the extension (Xcode
  27.1), iPhone engine rebuilt, 50 EUnit tests (one stale expectation in
  `ba_app_session_tests` fixed), 38 WebApp Node tests, the browser test,
  headless screenshots at 390 and 1100 px. Not verified: anything on a real
  iPhone (broadcast sheet opening programmatically, which apps' audio iOS
  delivers, background survival, sync quality), signing with the app group.
