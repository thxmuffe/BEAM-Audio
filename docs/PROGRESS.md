# Current implementation and validation

## Moving sound — 2027-01-01

A round's first member can send bell notes, a path and speaker positions; each
member works out how loud its own two channels are along the path. AVOIN's
spiral add-on uses it after a successful calibration. Tested with a simulated
sound card only; not heard on real speakers, not deployed.

## Timed calibration turns — 2027-01-01

A `turns` record lets a round's first member tell each member when to play its
sound quieter, up to 150 ms later, or with a chirp or seeded noise added, for
the calibration permission and without stopping the programme. The engine
applies it before the meter and the speaker recorder, which now also show a
hush. A local test with a simulated sound card checks the delay, level and added
sounds; real hardware was tried on one Mac speaker only. Not deployed.

## Quieter calibration Chat — 2027-01-01

Round progress is a debug line. A delay that changes is one ordinary line. A
calibration problem is an error only while the output playing has no delay at
all. A Device that cannot reach a time server three times in a row, 15 minutes
by default, says so as an error. The error rule is unit tested; the new Chat
lines have not been seen in a running Session.

## Offers are taken during the setup wait — 2027-01-01

A slow join on a Mac and two iPhones showed setups failing with no remote
candidates. One possible reason in the code: a Device waiting after a failed
setup also dropped the other side's new offer, so two Devices could keep
missing each other. An incoming setup now starts a path during the wait. Logs
record each setup sent, and received with what was done. Two iPhones that tried
at the same moment and heard nothing suggest that setups are also lost on the
way; that cause is still unknown. Unit tested only. Not tried on Devices.

## Test isolation after the Swarm split — 2027-01-01

Two fixtures started ba_device with its Swarm dependency and only stopped
ba_device. Stop both at final teardown so later tests can start their own
host. All 911 EUnit tests passed with local sockets enabled. All eight
Python runner tests passed after listing the offline marker experiment
among manually interpreted scripts. No full system run or deployment.

## First speaker software baseline — 2027-01-01

Two silent local listeners followed fixed changes within a second and
converged on 240, 480, 240, 60 and 30 ms through the five Automatic changes
in AVOIN's response fixture. Separately, with one listener already streaming,
a late listener reached audio-flowing, lost fresh audio when broadcasting
stopped and reached audio-flowing again after restart. Starting the CLI
broadcast before any listener timed out as documented.

AVOIN's 15 focused tests included ten synthetic speakers split into groups
of eight and three sharing a reference. In the simulated native room two
CLI Devices applied the same automatic Solfeggio round on join. The Android
headless service now reattaches to an existing connection. Kotlin compiled
offline. No app installation, physical power cycle, listening, motion,
microphone hardware, cross-network preference or ten-Device room check.

## Reference output and recovery checks — 2027-01-01

Solfeggio invitations can name the first member as the reference for
overlapping rounds. Existing invitations are unchanged. Older players
reject the extra field. The initiating and solving policy stays in AVOIN.

90 focused tests passed for invitations, playback participation, Device
recovery, saved Sessions, remote control, response time and stream routes.
In the local CLI primary-switch check, all three null-output listeners
reported zero missing frames, late packets or jumps. A backup recovered
ten packets and stayed primary when the blocked path returned. This checks
path failover, not loss of the broadcaster, WAN or physical playback.

## Gain dips during playback — 2027-01-01

[Offline NumPy experiment](../tests/Audio/control/playback-markers.py).
Four seconds of identical coloured noise with pauses at 16 kHz, distinct
smooth 2% gain dips per output, one reflection per output and unequal levels.
Direct correlation missed all ten. Fitting and subtracting the common
programme response first recovered all ten delays within 1 ms, as did
amplitude-scaled additive marks. An experimental eight-standard-deviation
cutoff accepted none of the unmarked, very quiet or moving cases (4 ms
travel change). One deterministic fixture with a known dry signal and
sample-aligned outputs. No listening test, music, codec, clock drift or
physical room evidence. Keep this out of live playback until measured.

## BEAM Audio depends on Swarm — 2027-01-01

The root project builds both OTP applications. Swarm owns its network
dependencies. The default Device retains its audio worker. The shared CLI
uses the host started by OTP and adds its VM workers before any Devices.
Mobile staging and the dependency and runtime checks include both applications.

Standalone and combined compilation passed. The core release contains 117
Swarm and 94 BEAM Audio modules with no overlap, unresolved imports or missing
applications. No upward calls. Five focused EUnit tests passed. Starting
and stopping a fresh default Device left the Swarm host running. The local
shared CLI test passed join, bidirectional requests, leave, rejoin and restart.
No physical audio, WAN, mobile builds or AVOIN packaging checked. Some Swarm
settings still use the `ba_device` environment for host configuration.

## Standalone Swarm OTP application — 2027-01-01

The [independent build](../src/Swarm/README.md#standalone-otp-application)
compiled all 117 Swarm modules. In a VM without Audio on the code path,
`application:ensure_all_started(swarm)` started the shared supervisor. Two
temporary Devices had different identities. After one stopped the other
answered readiness. Stopping the application removed the host. The sandbox
denied mDNS socket access. No network join, media or release checks.

The combined root build compiled unchanged. It still owns the default
Device and includes Swarm modules. Consolidate dependency declarations and
move the remaining `ba_device` configuration lookups behind the application
boundary when integrating the builds.

## Recent samples and bounded level pages

A 48-row remote reply encoded to 24,282 bytes, above the 23,040-byte limit.
The provider now shortens pages. In one paced pass against existing builds
the new live sampler read both streams and levels from 54 of 54 discovered
Devices without errors or backfill. Two provided meter samples. At the end,
48 had continuous playback evidence in the last minute and six were unknown.
This validated recent sampling, not deployment of the new page splitting.
The collector still reads through one Device. No proxy assignment is involved.

## Independent report indicators

The HTML report separates recent playback, health and diagnostic availability.
One live sample showed 40 of 54 discovered Devices with continuous playback
evidence, including 39 with failed level reads. Verified classification on live
data and focused cases. No collector, JSON schema or protocol changes.
The cause of unavailable level reads remains open.

## Remote control consent (2026-12-31)

A remote control invitation is accepted when the Device takes settings changes
without asking, has `allow_remote_control` on, or the person approves with the
join, which turns it on (`join --allow-remote-control`, or the page's dialog,
which has not been opened). Friendly now asks about settings changes. A headless
Android Device accepts them. `config set allow_remote_control always` was not
recognised before this.

## Android 9 and group commands (2026-12-31)

The Android engine libraries are built for Android 9, and a host can accept
remote control through `BA_ALLOW_REMOTE_CONTROL=always`. Fixed: `group_set`,
`group_forget` and `group_list` failed through the Device API, so `beamaudio
group` did not work. A remote `group_join` moved an emulated Android 9 Device;
`beamaudio group` itself was not run.

## Public sticky label enum

T-Man recommendations and Audio attention flags share the public
[base vocabulary](NEIGHBOURHOODS.md#public-sticky-labels). Exchange formats
and ranking are unchanged. Cross-peer carriage remains experimental.

## Self-paced problem reporting

One opt-in Watch samples voluntary replies without a roster. Eight local
shared-VM Devices produced an OK sample with Inspect enabled. The opted-out
Device did not appear.

### 500 silent Devices on loopback, 2026-12-31

One reader and 499 peers shared a VM, with Inspect allowed, neighbour target
four and local Reception. The 499 joined in 23.6 s. All 500 were authorized
at the start and end. A temporary test build added counters and set a 900 ms
floor on the local gossip timer lag measurement of 20 selected peers.
The real busy threshold was 500 ms. This simulates the symptom while leaving
the workers free to reply. No playback, actual stalls or WAN loss tested.

One continuous Watch, 20 reports/s, polled every three seconds. The reader
saw 5 affected peers by 3.24 s, 14 by 6.23 s, 17 by 9.23 s, 18 by 12.21 s
and all 20 by 18.23 s. No other peer appeared busy. These are first sightings
across polls, not one snapshot. The test harness alone knew the target set.

| Window | Seconds | Gossip sends | Sent bytes | kB/s | OK / closer arrivals |
| --- | ---: | ---: | ---: | ---: | ---: |
| Quiet before Watch | 30.27 | 10910 | 1219887 | 40.3 | 0 / 0 |
| Quiet with Watch | 30.30 | 24234 | 3681514 | 121.5 | 296 / 0 |
| 20 busy with Watch | 60.29 | 42171 | 5727418 | 95.0 | 637 / 131 |
| 20 busy after expiry | 30.25 | 10608 | 810034 | 26.8 | 0 / 0 |

Aggregate outbound gossip envelopes including forwarding, excluding transport
headers, ICE and Reception. The observed differences were 81.2 and 68.2 kB/s.
Background traffic changed over time, so these are estimates from one run.
During injection peers attempted 132 closer reports. 131 arrived in that
window, which does not establish a loss. The collector cumulatively discarded
44 arrivals at its local cap by the last poll, 15 already counted at the
first injection poll. Quiet sampling rose from 5% to 20%. After a burst the
controller halved both rates to 10% quiet and 50% closer. Frequent repeats
mean the fraction of reports marked closer cannot estimate prevalence.

### Healthy replies yield first

Repeated the preceding local trial with the same script and new sampling rule.
All 500 were authorized at both checks. Joining took 23.36 s. The Watch kept
problem probability at 100% and quiet probability near 9.84% during injection.

| Measure | Previous | Healthy replies yield first |
| --- | ---: | ---: |
| Affected Devices seen by polls 1 / 2 / 3 after injection | 5 / 14 / 17 | 8 / 15 / 20 |
| First poll showing all 20 cumulatively | 18.23 s | 9.21 s |
| Other Devices flagged | 0 | 0 |
| OK / problem arrivals during injection | 637 / 131 | 545 / 234 |
| Distinct Devices seen across injection polls, including retained rows | 377 | 353 |
| Cumulative collector drops at last poll | 44 | 4 |
| Quiet off / on, kB/s | 40.3 / 121.5 | 41.5 / 112.4 |
| Busy off / on, kB/s | 26.8 / 95.0 | 26.9 / 90.1 |

Subtracting each run's own background gives 81.2 to 70.9 kB/s quiet
(13% less) and 68.2 to 63.2 kB/s busy (7% less). No replies after expiry.
One run per policy, fresh identities, random sampling and different links.
The difference in detection time is an observation, not a guaranteed speedup.
The healthy sample narrowed. This still tests simulated lag on responsive
Devices, not blocked workers or audio under load.

### Native playback during a problem Watch

Local CLI trial with one synth broadcaster, nine native listeners rendering
to null outputs at 200 ms, and 490 shared-VM silent Devices joining during
playback. All 500 were admitted. The reader polled every three seconds with
a 20/s budget. The CLI readiness check now considers only audio counters,
so enabling Inspect no longer makes it wait for an impossible counter.

Without induced loss the ten audio Devices had Inspect enabled. No missing
frames, late packets or timing jumps during joins, two roughly 30 s windows
each with reporting off and on, or the broadcaster test clock shift and
recovery. The engine corrected its clock. Runtime stalls still appeared.

Repeated with Inspect available across the Swarm and 25% simulated sender
loss, including resends. Native counter deltas summed over nine listeners,
each window about 31 seconds, with a 22 s wait for expiry before the last.

| Watch | Packets | Backup recoveries | Missing frames | Late | Jumps |
| --- | ---: | ---: | ---: | ---: | ---: |
| Off | 69,297 | 3,359 | 0 | 0 | 0 |
| On | 69,001 | 3,397 | 0 | 0 | 0 |
| Off again | 69,066 | 3,525 | 5,568 | 0 | 0 |

The Watch saw 130 distinct respondents across polls, zero collector drops
and all eight listeners with recorded slow operations by the 6.2 s poll.
Those operations began before the Watch. The ninth had no stall. Seven
listeners lost frames in the final off window, with one primary change.
No observed playback penalty while reporting. The two off windows differ,
so this comparison cannot establish causation or a protective effect.

A separate four-Device check used 45% simulated sender loss, 80 ms
response and a Watch on the broadcaster. All three native listeners lost
frames (1,344 combined during the window). All three reported playback
trouble by the 9.23 s poll. One had a gap before the Watch began. The last
two gap windows ended after the last poll, so this verifies affected
listeners, not delivery of every incident. No physical speakers, radio
links or audible synchronization tested.

## Graphs without a roll call

A standalone graph now gossips one notice. Partial, watched and one-shot
graphs use the names in reports, falling back to IDs. Default collection
waits up to four seconds for a first reply, then uses its idle interval
within the original deadline. A fixed window still waits its duration unless
a row limit is reached. A one-row graph stays local. Explicit CLI checks
can still compare against a known test population. No sender-side sampling
yet. Combined Monitor and separate list requests remain. 34 focused tests
passed. No live Session or large-scale run.

## Levels are recorded only around trouble — 2026-12-31

A Device holds the last minute of levels aside and records for five minutes
after its own playback fault, stall or slow call, or a neighbour's flag. Reports
and summaries therefore show no levels for a healthy Device. The report page
calls one that answered, with no playback fault, OK. Unit tests only; the flag has not crossed two
running Devices.

## Level history keeps one row in ten seconds — 2026-12-31

Levels were 73% of a 21-Device report, at four rows a second. A row now stands
for ten seconds and keeps the loudest peak, longest delay and longest queues
(owner's choice). Short silences no longer show in levels; dropouts are still
recorded as stream events, which are unchanged. Unit tests only; needs a new
build on every Device.

## A press listens, then settles — 2026-12-31

After a new Automatic choice or parameter the writer listens for 5 to 20 s and
settles up or down (owner's choice). Before, a lower value was decided after
250 ms and refused while any listener had not answered. Lowering without a press
still waits for everyone. Unit tests only; needs a new build of the writer.

## Each Device says what Response time it needs — 2026-12-31

The graph report carries `needs_ms`, and the list's Needs column shows it. Older
builds ignore the field. Checked with two silent local listeners, which showed
10 ms each; not tried on real Devices.

## A late joiner learns who is playing — 2026-12-31

What only neighbours hear (playing, rating) was handed to a new link only when
that neighbour sent no digest, so a Device that joined after others were playing
showed their speakers as ready. It is now handed to every new link. Reproduced
and checked with four silent local Devices; gossip unit tests pass. Not tried on
real Devices; needs a new build on the Devices that hand it over.

## Report helpers removed — 2026-12-31

Helpers that read parts of a report were built for tests (`43eeb381`) and removed
on the owner's decision, with the merging by parts. With 60 silent local Devices
they answered for 59 of 60 and were not faster. [Problem reporting](REPORTING.md)
is designed on the existing Watch instead; nothing of it is built.

## No lowering while a listener is silent — 2026-12-30

With 40 listeners known and one quick one heard, the policy asked to go from 3000 ms
to 217 ms right after a parameter change and to 156 ms in Fast. Which of these, if
either, happened in the large Session is not known. Now no rule lowers the value
until every listener heard recently has a fresh delay (owner's choice; lowering is
slower). Listeners never heard are still not waited for. Unit tests passed; not
tried on running Devices.

## A summary answered by every Device — 2026-12-30

`report --summary` and group reads asked 16 Devices at once, though a Device may run
3 history reads with 12 waiting. The rest were refused at once as busy. They now ask
3 at a time. With 100 silent local Devices a summary was answered by 16 before and
100 after, in 7.6 s. It still details at most 16; the others count in its totals and
lists. In a slow network, Devices not reached within 60 s report a timeout.

`report --ui` was then run for 90 s with 20 silent local Devices that had speakers,
each in its own VM: levels, streams and joins were read from all 21 Devices. How soon
each was first read was not measured. This says nothing about hundreds of Devices.

## Calibration results stay in their group — 2026-12-30

`spatial` and `loudness` moved from the river to group delivery with repair.
Unit tests passed. The owner reports it works on the local Devices (2026-12-30).
All members need this build:
older ones neither receive these results nor send them to newer ones.

## A local source for a listener that has none — 2026-12-30

A listener whose two sources are both outside its network now asks its local
neighbours, trades the standby for one, and switches when 16 of its copies
arrive within 50 ms of the current ones. The playing connection stays until
then. Stream unit tests passed. Not tried across two networks or heard.

## Experimental spare exchange, step 5b

The default policy remains the control. [Opt-in peer sampling](SWARM-COMPARISON.md#5b-experimental-spare-exchange)
uses the existing Session owner and signed neighbour frames. Core compiled.
105 focused tests passed and the dependency check found zero upward calls.
Replay showed successful admission via a spare without a contact lookup and
fallback after two failed probes. A local silent run with 16 Devices and a
Monitor settled with 17/17 reporting. It recorded 17 received samples
(8,450 signed record bytes). That verifies traffic. Live replacement,
lookup savings, churn and comparative performance remain for 5c.

## Bounded Reception refresh

A search can ask Reception once more after exhausting its contacts. The
20 s deadline and retry delays are unchanged. Core compiled, 17 focused
tests passed and the single-loss replay remained at one lookup per case.
The [silent baseline](SWARM-COMPARISON.md#bounded-contact-refresh) passed
with 101/101 at target, p99 7,016 ms and max 14,028 ms. Live refresh
frequency and extra Reception cost remain unmeasured.

## Search expiry investigation

Two isolated silent repeats passed. [A traced 26 s join](SWARM-COMPARISON.md#tracing-the-slow-joins)
spent 20 s searching the same contact list and 5 s in backoff. The original
23 s case remains ambiguous. No runtime policy or timer changes.

## Failed contact ordering and repeated baseline, step 5a

Unknown contacts now rank alongside expired failures for either clock sign.
Core compiled, 16 focused tests passed and the eight replay cases all reached
the fresh contact first. The isolated 100-Device silent load test passed
with 101/101 including Monitor. [Repeated measurements](SWARM-COMPARISON.md#5a-control-after-correcting-failed-contact-order)
show a lower median and higher p99. The live cause remains unverified.
HyParView has not been introduced.

## Neighbour baseline, step 5a

[Comparison and measurements](SWARM-COMPARISON.md) recorded for build
0.779 (ec2dade+). The local silent load test passed using an isolated runtime
home to preserve previous results. All 101 participants reached the fixture
target of four. The aggregate script read both graph snapshots. The offline
replay reproduced clock-dependent ranking of failed contacts. No production
code changed. Live churn, normal target seven and alternative policies remain
to be compared.

## Indirect discovery and group reads, step 4c

Swarm probes up to 16 indirect candidates already known through connected
neighbours. Selection requires the target's signed answer. Probes stop at
missing routes. The existing parallel report worker now also serves group
reads. Short reads keep the learned route on their first attempt. Only the
timed fallback discards it, so a short read can time out on a stale route.

110 focused EUnit tests passed. The [gossip tests](../tests/Swarm/unit/swarm_gossip_server_tests.erl)
used signed records on simulated links. A learned about C through B,
negotiated with C and read a simulated temperature through B. At a dead end
no discovery copy reached another neighbour or Reception. The dependency
check found zero upward calls. No live network, multi-member delivery,
large-scale coverage or mixed-build measurements yet. Calibration remains
one hop.

## Stream discovery replay, step 4b

[Relay recovery test](../tests/Audio/unit/ba_stream_discovery_tests.erl)
passed locally. Starting with an incoming listener seek, the relay forwards
to a provider. The provider's confirmation updates the relay's knowledge.
Only after simulated fresh input does the relay confirm its own extended
path to the listener. After loss, a fresh search through another provider
restores confirmation. A delayed old reply cannot overwrite the new path.

The replay uses stream handlers and their direct gossip messages. It supplies
membership, delivery, connection choice and native freshness events. It does
not verify sockets, automatic failover, playback or indirect group delivery.
A feed confirms the immediate sender's ability to supply audio. Indirect
protocol selection needs an answer attributable to the selected Device.

## Route discovery, step 4a

[swarm_route_search](../src/Swarm/session/requests/swarm_route_search.erl)
plans sends and deadlines in the caller's state. No additional process or
wire change. A completed forwarded search used to block later searches for
the same publication indefinitely. It now holds only the remaining pacing
interval, then expires. Duplicate IDs remain separately bounded.

48 local EUnit tests passed across route search, stream host, stream route
and calibration player. The dependency check found zero upward calls.
Tests exercised search decisions without live transport. Multi-hop delivery,
hardware playback and large-session performance remain unverified here.

## Negotiated neighbours and calibration, step 3

The owner confirmed mobility in step 2c. Step 3 adds no join exchange.
Swarm handles the signed one-hop offer and immutable membership. Audio
supplies the player role and older-peer rule. AVOIN chooses the round.

Local EUnit passed for gossip and calibration (90 core, 20 AVOIN). After
factoring validation and legacy selection, three focused tests passed for a
signed exchange on fake links, timeout and departure, and mixed membership.
The dependency check found zero upward calls. No live mixed-build round,
latency measurement or Azure deployment was performed.

## Link interface, steps 2b and 2c

`swarm_direct_path` hands out and accepts link setups without route tags; a
setup answering a neighbour search carries only its search ID. Gossip decides
how each travels. STUN and TURN servers, and remembering that a Device needs a
relay, moved to [swarm_network_events](../src/Swarm/session/swarm_network_events.erl).
Reception and wire formats are unchanged.

A new test with a stand-in link covers a peer starting over: the neighbour slot
is freed, a new offer goes out and the neighbour is restored. All 821 unit tests,
the dependency check, and the local neighbour, restart and reconnect tests
passed. A phone moving between Wi-Fi and mobile has not been tried.

## Link interface, step 2a

[swarm_link](../src/Swarm/network/swarm_link.erl) is now the only module that
knows ICE: the agent, offer and answer, candidate choice, route reading and
link events. It is not a process, so sending is still one table lookup and a
call to the agent. `swarm_direct_path` keeps which paths exist, their deadlines,
neighbour acceptance and relay servers. Wire format and status output are unchanged.

All 820 Erlang unit tests passed, the dependency check found no upward calls,
and the local neighbour test passed, including path restart and a signalled
network change over loopback. Not tried: apps, real networks, a phone, or old
and new builds in one Session.

## Neighbour policy, step 1c

The production policy initializes neighbour state, checks admission replies,
updates accepted peers and derives presence from the links currently up.
The Session still activates paths, remembers peers and publishes changes.

Three deterministic replays passed with only the policy and test module
compiled. They cover replacement after departure, a retry with a late reply
from the same peer, and restoration before a replacement answers. Departure
is replayed from the path-down event after closure. The focused run passed
all 16 tests including the replays. The dependency check found zero upward
calls across 187 modules. No live transport or scale tests were run.

## Neighbour policy, step 1b

Moved candidate ordering, branch quotas, search progression, slot offers,
failed-contact history and retry decisions into `swarm_neighbour_policy`.
The Session supplies time, IDs and link observations and executes the actions.
Wire formats, supervision and the current search algorithm remain in place.

All 24 focused neighbour and join tests passed. The dependency check found
no upward calls across 187 modules. No multi-Device regression or performance
comparison was run. Full event replay is the next step.

## Neighbour policy, step 1a

Extracted capacity checks, reservation release and the choice of repair
after path loss into [swarm_neighbour_policy](../src/Swarm/session/swarm_neighbour_policy.erl).
The Session remains the owner. Discovery, link operations, timers and
publication still run through the existing code. No new process or wire change.

All 22 neighbour and join tests passed. The dependency check found zero
upward calls across 187 modules. The sandbox denied mDNS startup.
No multi-Device regression or performance
comparison was run. Candidate selection and search timing remain coupled
to network operations.

## Solfeggio through the Device interface

All 20 selected AVOIN EUnit tests passed. The added test checks discovery,
local invocation, refusal before joining and isolation of a late provider.
AVOIN's `tests/control/calibration-playback-integration.py` passed using
local Reception and the native engine with simulated sound cards. A plain
Device played in sweeps and Solfeggio, sent empty arrivals, kept its delay
and could not start a round. Both recording Devices applied the final round.

The first check incorrectly expected a correction with only one recorder.
The solver needs another Device's arrivals. The test now checks both cases.
Physical hardware and multiple full Audio Devices in one VM remain untested.

## Device API enums

Rights, policy keys and values, consent answers and presets declare their
choices once. Device discovery and assistant help expose the same choices
that dispatch validates and converts. Wire values remain strings.

All 12 focused Device and assistant tests passed, including scoped startup,
different rights on plain and Audio Devices, optional parameter conversion
and rejection of invalid input. No app build or regression run.

## Audio as a Device application

The Audio command provider now supplies its Device worker. Audio owns
response selection, delay watching, silence and broadcast inheritance.
Swarm keeps the Session process, signed transport and consent tokens.
AVOIN uses the renamed response setting module. Native media is unchanged.

All 146 focused core tests passed, plus three standalone Swarm tests and
13 AVOIN response policy tests. After centralizing silent CLI composition,
the expanded Device policy test passed separately. The dependency check
found no upward calls across 186 modules. The sandbox denied mDNS startup.
No hardware playback, network discovery or large regression run was verified.

## Membership rights and local consent

Moved public rights and approval commands into Device and audio resource
rules into Audio. AVOIN calibration uses the audio policy. Swarm keeps
wire records, saved membership state and the serialized settings and
revocation mechanisms. Shared CLI Devices select the audio policy explicitly.

The focused core run passed 62 of 63 tests. The new test was waiting on
its own inspection token. After releasing it before revocation the isolated
rerun passed. Three tests also passed with Swarm compiled alone. All 19
selected AVOIN tests passed. Dependency checks passed for 184 modules.
No app builds, physical audio, mixed-version or scale tests in this step.

## VM services and Device supervision

The host now owns logger and bind address setup, trace hooks, process groups
and the VM monitor. The Device supervisor supplies the same ordered worker
list to both modes. The default root retains its registered name and restart
boundary. No extra process is needed per Device.

23 focused EUnit tests passed. Recovery coverage includes monitor failure,
shared registry loss, stale handles, host shutdown and default Device
survival. The test build passed the dependency check across 181 modules.
No app packaging, live network run or scale regression in this step.

## Public command composition and dispatch

[Device](../src/Device/device_api.erl) now owns provider validation, command
discovery, caller method lists and application dispatch. The CLI, app bridges,
web service and assistant use that catalogue. Standalone Swarm uses a fixed
handler. The API provider behaviour moved from swarm_device_api to device_api.

Core and web bridge compiled. Passed 43 focused core tests and 20 AVOIN
tests. The updated Device tests passed again after adding the standalone
installation guard. Three Swarm tests also passed with only Swarm compiled
in a fresh VM. Dependency check passed for 181 modules. No platform builds,
live network trials or scale regressions were run.

## Component lifetime

Default and scoped Devices share command validation, startup worker order
and late command registration. AVOIN installs its calibration API through
`device:install/2`. Command-only registration leaves workers running.
Providers with new workers must be selected at startup.

Eight core and twenty AVOIN EUnit tests passed. The lifecycle test also
passed with checks for worker restart and shutdown, rejected late worker
installation and default operation before a shared host starts. Dependency
check passed for 180 modules. Both paths were exercised in one VM. Separate
processes, app packaging, hardware and scale were not tested in this step.

## First Device interface

The [local Device API](../src/Device/README.md) reuses the existing handle,
supervisor and command dispatcher. Providers can differ between Devices.
Seven focused EUnit tests passed across device_tests, swarm_device_tests
and swarm_device_api_tests. The dependency check on the test build found
no upward calls across 180 modules. No dedicated VM comparison, hardware,
live Solfeggio round, app build or regression run in this step.

## Device architecture review

[Mapped Device responsibilities and reviewed existing models](DEVICE.md).
Default and scoped Devices select providers differently. The shared CLI
supplies three providers explicitly. The review informed the first local interface.

The owner reports 1,000 silent Devices joining in roughly a minute or less.
This is a useful scale target. Timing, graph settlement, resource use and
delivery percentiles have not been independently measured in this review.
The silent run provides no evidence of audio stream capacity.

## Source layout and product commands

Moved core sources, tests and build targets into their respective layers.
Swarm retains the generic Device API. Apps composes it with the Audio
providers. AVOIN registers its private tools, host handler and CLI commands.
Its aliases now live in that checkout. No generated products were migrated.
Rebar discovers ba_device through the application descriptor in src/.
After setting aside the old core ebin directory, all 175 core modules
compiled and the AVOIN OTP release assembled without duplicate modules.
Full rebuild, manual checks, regression tests and VM measurements are pending.

## Multiple local Devices

Implemented [Device handles](../src/Swarm/README.md#local-device-handles)
and an optional supervisor for extra Devices. The scope helper resolves
workers, ETS and pg membership. The default app retains its existing names.
Additional Devices share a pg service with separate group keys. Failure of
that shared service stops its dependent Devices. Restart them explicitly.

The isolated Swarm build ran two Devices without Audio. Tests covered
different identities, settings and consent, token isolation, notifications,
worker restart, scoped spawn, stopping one Device, restoring saved state,
and fresh ephemeral identity. Existing focused tests passed, including
the local graph tests rerun with interface access. After consolidating
worker initialization, all 37 focused checks passed. No live Devices,
network join, hardware, packaging or scale measurements.

Each Device now owns Session trees, connected peers, Reception connections,
TURN offers and relay demand. Scoped jobs and Swarm reply handles retain both
Device and Session. The optional host supplies networking components only.
The isolated build passed three tests including two local trees with the
same ID, separate identities at the same Reception URL (offline resolver),
and stopping one Device. The combined build passed 30 focused tests including
two ExICE agents gathering on one loopback address with separate credentials
and UDP ports against a local STUN responder. The dependency check found zero
upward calls and zero Swarm calls to Audio. No live join, external STUN,
TURN allocation, audio regression or memory and latency comparison yet.

### Shared VM CLI and network checks

The CLI now starts silent Devices in one optional host per CLI home.
The default remains separate VMs. The shared host loads the normal CLI
inspection and graph providers without starting media workers.

The two-Device CLI test verified distinct identities with one OS PID,
bidirectional collections, a direct remote join-history read before and
after leave/rejoin, persistent identity on restart, and stopping or killing
one Device while the other stayed up. Chat and ban tests passed in shared
mode. Four shared Devices joined a separate Monitor over local Reception.
The first graph collection exposed a missing stream payload provider.
After wiring it in, all five reported, answered the Watch, converged to
four neighbours each, connected over UDP and synchronized to local SNTP.
Swarm still has zero upward calls and zero calls to Audio. No WAN, audio
regression, hardware, large-scale or comparative performance test.

## Isolated Swarm check

Compiled 105 Swarm runtime modules with `erlc -Werror` into a temporary
directory, compiling behaviour definitions first. Used the existing generated
manual header. Excluded the separately built webapp. A fresh VM with OTP
and these modules, without `ba_device.app` or Audio, passed 11 invitation,
request and return-route tests. Two scoped `swarm_reads` workers registered
separately and stopping one left the other alive. No full Device startup,
peer connection or hardware test.

## Application lifecycle

The [BEAM Audio application](../src/ba_device.app.src) supplies the
application workers, early shutdown list, stall history destination and
gossip lanes. Swarm runs the supervisors and sequences departure. Audio
subscribes to clock readings and neighbour changes. The application clears
trace callbacks at shutdown.

Compared the compiled supervisor specifications with the previous commit.
All 12 Device and 15 Session children retain their order and flags, with
the stall worker using its renamed module. The 30 declared registered names
and six gossip lanes matched. The test profile reported zero upward calls
and zero static Swarm-to-Audio calls across 177 modules.

41 lifecycle, recovery, consent, clock and trace tests passed. Another nine
stall tests passed after separating engine diagnostics. The sandbox denied
mDNS during the first run. No live discovery, native playback, packaging
or independent Swarm build was tested.

## Shared CLI launchers

The same command tree supports a host-selected UI and calibration default,
and uses the existing response setting levels. The local Device advertises
installed features so a client can flag a missing controller or solver.
Core and web bridge compiled. 91 CLI tests passed. A temporary Device
endpoint verified the two launchers' asset, response time and calibration
requests on macOS. No live playback, browser, calibration or Windows test.

## CLI split

Swarm handles Device selection, local socket requests, membership, inspection,
network measurements and graph checks. Audio assembles the CLI, boots the
combined Device and provides playback, calibration, stream and level history,
speaker checks and monitor presentation. Rebuild the web bridge with the
core because it now calls `swarm_cli_device`.

All 157 focused EUnit tests passed. The compiled command specifications
matched the previous revision with handler functions excluded. The web
handler compiled separately. Static Swarm-to-Audio dependencies fell from
7 module pairs to 1 (`ba_app` to `ba_audio_trace`), with zero upward calls.
No packaging, live CLI or hardware test. The launcher still starts the
combined application.

## Device API split

The Device API combines 35 shared commands, 24 BEAM Audio commands and
13 maintenance commands. The list is now grouped by provider. Comparing
sorted compiled declarations and window, host and owner method lists with
the pre-split build found identical definitions and permission sets.
Stream hosts now subscribe to network changes through the published-state
service. The network command no longer enumerates media workers.

All 53 focused EUnit tests passed. The test profile has 7 static
Swarm-to-Audio module pairs, down from 18, and zero upward calls.
No app packaging, live network transition or hardware test. Disabling
command providers only tests the command table. Independent startup and
the application snapshot provider remain separate work.

## Measurement sources

Swarm samples network and runtime independently. The BEAM Audio provider
adds audio and clock to the same recorder. Source validation lists the
configured names. Renamed the recorder, gossip counters and river modules
to `swarm_measurements`, `swarm_gossip_heard` and `swarm_gossip_river`.
The recorder's registered process and ETS table follow the new module name.

The test profile has 18 Swarm-to-Audio module pairs, down from 19, and
zero upward calls. All 89 focused EUnit tests passed. The gossip fixture now
publishes a scoped label instance so Device-list workers can reply without
a launcher identity. The repeat run logged no worker errors. No packaged
app or live hardware test.

## Chat commands and configuration policy

`swarm_chat_command` dispatches local commands and preserves ordinary text.
`swarm_config_request` handles gossip, approval, expiry and replies. Audio
owns the command vocabulary, settings policy and device actions. Existing
topic names, result values and saved request IDs are unchanged.

The compiled test profile has 19 Swarm-to-Audio module pairs, down from 24,
and zero upward calls. All 49 focused EUnit tests passed, including plain
text, unknown commands, private prompts, the speaker privilege exception
and declining then accepting separate settings requests. No live Device
or hardware check of deferred volume or speaker switching.

## Device state and summaries

`swarm_device_state` builds network rows and exposes the configured
application view. `swarm_device_summary` owns join timing, history paging
and network report fields. The combined Device snapshot and playback
summary now live in Audio. Renamed the log reader to `swarm_assistant_log`.

The test profile has 24 Swarm-to-Audio module pairs, down from 34, with
zero upward calls. All 58 focused EUnit tests passed. Tests covered a
network view without audio workers and the combined view with published
membership. The network fixture supplies its own Reception URL. No packaged
app or hardware test. Application startup still selects the Audio provider.

## Inspection and monitoring split

Swarm keeps network observations, join history and request delivery.
BEAM Audio provides inspection policy, capabilities, combined reports and
meter data through the existing application configuration. Device lists
can resolve names without asking an audio worker. The wire format is unchanged.

The compiled test profile has 34 Swarm-to-Audio module pairs, down from 47,
and zero upward calls. All 63 focused EUnit tests passed, including scoped
Device labels and the inspection field allowlist. No packaged app or live
Device test. Combined Device state, summaries and startup still depend on Audio.

## Swarm names (2026-12-27)

Swarm modules drop the `ba_` prefix as they are worked on; it stays for audio.
Renamed: `swarm_collection` (was `ba_quiescence`), `swarm_watch`, `swarm_monitor`,
`swarm_session_report`, `swarm_device_api`, `swarm_direct_path`, `swarm_gossip_work`
and `swarm_saved_sessions`, with their tests. Messages between Devices and saved
settings do not contain these names.

Crash notices and the assistant's log reader recognized the core's own modules by
`ba_` only, so a crash in an already renamed module gave no notice. Both now accept
`swarm_` too.

## Asking the whole swarm (2026-12-27)

`swarm:request/3` asks one peer or the whole swarm ([interface](SWARM.md)). The
connection graph, Monitor, Device list and Session report all use it. Each Device now answers at a
random moment within a window that grows with the Session. The wire is unchanged.

With every gossip queue made ten times slower, to imitate about 1,000 Devices with
100, 48 to 67 of 101 Devices reported without spreading and all 101 in each of
five rounds with it, with no packet dropped or expired. A graph of three Devices
takes about 2.2 seconds.

The 100-Device load test gives all 101 reports, but its sound check is at this
Mac's limit: listeners re-request too many audio packets while the CPU is at 100%.
Today it failed in 2 of 5 full runs with the change and 1 of 4 without. With 60
Devices both pass and no packet is lost.

## Windows after the folder split (2026-12-27)

`beamaudio.cmd`, Reception's version script and AVOIN's `Start Web UI.cmd` still
named the old `src/` folder, so on Windows no CLI Device started and Reception
showed the version "unknown". Two faults in the core came up behind that:

- Joining a Session just after closing it was refused as an invalid invitation
  while the close was still going on in the background. The join now waits for it.
- `beamaudio ui` without options moved a running web service to port 8766 and the
  core pages. It now keeps the port and assets that nobody asks to change.

`session-volume-integration.py` needs Xcode and is now registered as macOS only.
Builds from before the split leave old modules in `builds/`, which the
dependency check reports; a clean build removes them.

## First Session of a fresh install (2026-12-27)

The Device tells its UI whether it has ever known a Session
(`swarm_saved_sessions:view/0`). A fresh install creates and switches on
"<device name>'s group" unless it opens with an invitation. Forgetting every
Session does not count as fresh. Unit and browser tests pass; no packaged app
or phone has been tried.

## Why 100 Devices do not all report (2026-12-27)

The 100-Device load test failed at "graph joined" before and after the folder
split: 61 of 101 Devices reported before it, 52 to 75 after it. The Session itself was whole:
asked one by one, all 101 Devices formed one connected graph with 4 to 8
neighbours each. A `list`, one small answer per Device, reached all 101.

Graph reports take several packets each and arrive at the asker in one burst.
Its report queue in `swarm_gossip_work` held 128 packets; the Monitor dropped 861
and no reporting Device dropped any. One lost packet loses that Device's report.
A scratch copy with only that limit raised to 4,096 passed the complete test,
with all 101 reports in 14 seconds.

The limit is now 1,600: what the queue can process, 800 packets a second,
before its two-second age limit. The complete 100-Device test passes with it:
all 101 reports in 10 seconds and no packet dropped. 55 packets expired in the
queues while audio started, without losing a report in the final graph.

## Audio and Swarm folders (2026-12-27)

The core is split at the top into `src/Audio/`, `src/Swarm/`, `tests/Audio/` and
`tests/Swarm/` ([layout](BUILDING.md#where-things-live)). Streams are audio
because they use RTP. Swarm is the default when in doubt. Files moved without
renaming modules or changing the wire. AVOIN uses the new core paths.

The dependency check now also lists calls from Swarm to Audio: 47 today, in a
baseline that may only shrink. `rebar.config` names both unit test folders,
because rebar3 otherwise skips tests not named after a module.

On this Mac all 759 core unit tests, the web tests and every Session and audio
test available here passed, including the 16-Device load test. The Mac engine,
web UI, website and unsigned iPhone app build. The load test sizes share one
runtime folder, so run them one at a time.
Android, Windows and Linux builds are not yet verified.

The [phone test](SWARM-ROUTING.md#phone-test-of-the-retry-27-december-2026) of the
immediate retry answered within a median 32 ms of a direct path forming. How long
that path takes to form is now the limit.

## Read retry investigation (2026-12-27)

Renamed the read server and transport event adapter to `swarm_reads` and
`swarm_network_events`, including the read deadline test module. All 100
tests in the five affected EUnit modules passed after the rename.

Tidied both without changing behaviour: one deadline check in `swarm_reads`
and one local send in `swarm_network_events`. All 759 unit tests, the layer
check, the neighbour recovery test and the Inspect log read between two CLI
Devices passed. The last two run over loopback and do not lose a relay
during a read.

[Controlled relay loss](SWARM-ROUTING.md#retry-after-relay-loss) showed
that waking the only retry early saved about 2.2 seconds on a working path.
Dropping its reply exhausted either policy. The original phone loss remains
unlocated. The initial experiment used a temporary fixture.

Implemented one extra direct-path retry with the original absolute timers.
All 83 gossip and read deadline tests passed, including a dropped immediate
attempt, duplicate greetings and a partial reply. No deployment or phone
retest yet.

## Mixed-version phone reads (2026-12-27)

[120 baseline reads](SWARM-ROUTING.md#mixed-version-phone-test-27-december-2026)
succeeded across two iPhones and both Mac builds. One direct read retried.
A forced relay loss recovered via the older build. A compound loss timed out
and the following three direct checks succeeded. No runtime change or deployment.

Renamed the test modules to `swarm_gossip_tests` and `swarm_measure`.
All 20 focused checks and the lookup benchmark passed under the new names.

## Compact incoming read routes integrated (2026-12-27)

[swarm_gossip](../src/Swarm/session/gossip/swarm_gossip.erl) owns the private
[return routes](SWARM-ROUTING.md#expiry-and-cleanup) and their cleanup timer.
The `ba_gossip` API, registered role and shared table keep their names.
Removed the test-only routing switches. Unknown and expired routes stop a
reply. Verified legacy ID mismatches retain addressed fallback.

The normal rebar3 build included the owner and route store. All 30 focused
EUnit checks passed, including idle cleanup in the GenServer, relay loss,
late blocks, duplicate tracing and collection and watch routing. No deployment,
real-device interoperability run or live latency measurement.

## Compact read expiry and cleanup (2026-12-27)

[Expired and unknown routes](SWARM-ROUTING.md#expiry-and-cleanup) stop the
experimental reply path. Only an observed ID mismatch permits older-peer
fallback. The 500-read fixture released the private table after 65 seconds
and allocated a fresh one on the next write. All 20 focused EUnit checks
passed. Both non-test gossip modules compiled without compact store imports.
No live integration, deployment or device tests.

## Swarm gossip module names (2026-12-27)

Renamed the two forwarding modules to `swarm_gossip_receive` and
`swarm_gossip_send`. Updated callers, tests and current documentation.
Both modules compiled outside the test profile with warnings as errors.
All 17 focused checks passed again. Compact storage remains test-only.

## Compact routes in multi-hop forwarding (2026-12-27)

[Five paired cases](SWARM-ROUTING.md#paired-forwarding-check) passed with
the general and compact stores. The 17 focused EUnit checks included route
ordering, cleanup and caller deadlines. Non-test compilation with warnings
as errors before the module rename produced matching BEAM code checksums for both touched gossip
modules against commit `dc98ba6`. The candidate is test-only. No deployment,
live network test, expiry-boundary forwarding test or latency benchmark.

## Temporary read storage comparison (2026-12-27)

[Compared existing and private ETS storage](SWARM-ROUTING.md#compact-storage-experiment)
using the same 1,000 verified attempts. ETS growth fell from 1,042,488 to
362,488 bytes. All private rows expired while idle. The empty table retained
20,984 bytes. The private lookup including expiry cost about 51 ns more per
hit in a local microbenchmark. Two focused EUnit tests passed and the fixture
compiled with warnings as errors. No live routing, wire or audio change.
The candidate has not carried real replies.

## Outstanding reads and relay storage (2026-12-27)

The [opt-in measurement](SWARM-ROUTING.md) compiled with warnings as errors
and completed on OTP 29. All 500 unanswered reads retried and timed out.
Workers, timers and monitors cleared. The simulated relay retained 1,000
expired rows until the next store. The return hop accounted for 80,000 of
1,042,488 bytes of ETS growth. Library comparisons used published interfaces
and source. No alternative backend, live traffic or runtime change.

## Swarm replies and relay recovery (2026-12-27)

Remote reads now give [the Device handler](SWARM-READ.md#what-c-knows) an
opaque reply handle. Consent stays with the Device. The adapter retains the
request ID, encoding, block sizes and existing return path. Local reads still
return their result directly.

Rebar3 compiled the core and all 18 focused EUnit checks passed. The fixture
lost B before C replied and recovered over a new direct link on the existing
retry timer. A separate check used a handle from another scope and verified
that the original scope sent the response. No live network test or deployment.

## First Swarm peer read (2026-12-27)

[Device facts now use Swarm](SWARM-READ.md). The existing scoped read worker,
signatures and return hops remain. Invalid local read arguments now return
`{error,invalid_request}`. The cache ignores stale replies. Earlier core plans
are [archived](old-stuff/2026-12-27/PLAN.md). Product planning moved to AVOIN.

Compiled with rebar3. Twelve focused EUnit checks passed across Device facts,
read deadlines, request validation and two relay scenarios. Transport endpoints
and local capabilities were simulated. No live network, playback or deployment
checks. The responder still uses the existing reads implementation.

## Earlier interface proposal

Documented the target [Swarm interface](SWARM.md) and [gradual extraction](PLAN.md#extracting-swarm). The Erlang examples are proposals. No runtime, package or wire changes were made.

Added a protocol architecture proposal and [initial CDDL](protocols/neighbour.cddl). zcbor 0.9.3 accepted four synthetic signed records from the existing local BEAM build (request, accepted, full and departure). It rejected an invalid decision. This checks structure only. No new negotiation, interoperability, runtime or deployment changes.

AVOIN added local two-platform TestFlight packaging. Shell syntax, Swift parsing and entitlement generation checked. Signing, runtime behaviour and upload remain unverified.

## Response time and chat in their own page modules (2026-12-27)

AVOIN's `app.js` went from 837 lines to 588: `response-time.mjs` has the slider, its steps
and the delay dots; `chat.mjs` has the messages, notices, private AI and composer. Both are
installed like Settings and Share. Behaviour is unchanged.

Checked: the browser test, web unit tests, and one temporary chat scenario with identical
results on the old and new page. Not tried in a built app.

## Small AVOIN duplicates and unused styles (2026-12-27)

The iPhone app uses the shared `NetworkPathWatcher`, as the Mac app does, and
`calibration-clock-integration.py` uses `cli_session.py`. `app.css` lost the rules whose
class or id no page code names (212 lines): old Session tabs, toolbox, role badges and
request banner.

Checked: the clock test, web unit tests, an unsigned iPhone build, and equal computed
styles for every element of the five preview pages, wide and narrow, light and dark.

## One ChatGPT client (2026-12-27)

Mac and iPhone use `ba_chatgpt`, as Windows and the CLI do; the Swift client is gone.
When the client needs a login saved or the browser opened, `ba_assistant` answers the app
with that step and an `attempt`, and goes on when the app sends the attempt back. Logins
the Swift client saved are read once more and converted. The iPhone bridge now reads
requests longer than its socket buffer (about 9 KB), and app requests may be 2 MB: one
over 64 KB used to close the Device connection.

Checked with unit tests and an iPhone compile of the shared Swift code. A real sign-in on
Mac and iPhone is still to be done by hand.

## One stream lookup and output lifecycle in the engine (2026-12-27)

`Engine::find_receiver` finds a received stream by its ID, as `find_sender` does for sent
ones. In `speaker/output.cpp`, `open_output`, `close_unused_output` and `replace_receiver`
(fade out, swap, free later) each replace two or three copies. Commands, replies and error
texts are unchanged.

## Shared helpers and one CLI test setup (2026-12-27)

`ba_hex:random/1` makes identifiers and `ba_authentication:device_id/0` gives this Device's
ID. `ba_json` holds the largest exact integer and the atom-to-text rule. The Device API lists
capabilities and policies once, for its checks and its help text. Wire formats and the public
command list are unchanged.

`tests/Swarm/control/cli_session.py` runs Reception, a time server and disposable CLI Devices for 21
checks that each did this themselves. They now all use the local time server.

## One entry point for inspection (2026-12-27)

`ba_inspection:ask/2,3` reads this Device or another. The Device API and the Session
report no longer choose themselves. `answer_read/2` checks consent once for every kind
of read. Rules unchanged: public capabilities need no consent, logs need the full
Inspect consent, and Strict permits the other diagnostics.

60 related unit tests, the dependency check and `cli-inspect-policy-integration.py`
(two local CLI Devices, log reads) passed. Not run in an app.

## One place for meter readings (2026-12-27)

`ba_meter` turns an engine level into a meter and holds the rule that a signal counts
for one second, while the volume knob stays. The app view, graph report, Monitor, CLI
graph and Inspect use it. The Monitor's own marks for older readings are unchanged.

Old and new code gave the same meters for generated readings. 80 related unit tests, the
dependency check, `session-monitor-integration.py` and `cli-self-listen-integration.py`
passed. Not run in an app.

## The Device report is apart from the Session graph (2026-12-27)

`ba_device_report` builds, encodes and checks what one Device reports.
`ba_connection_map` collects reports and makes the graph. Each report field is
declared once, in `field/2`. The wire format and what is refused are unchanged.

Old and new code gave the same encoding, decoding and graph for 200,000 altered
reports. 92 related unit tests, the dependency check, `session-monitor-integration.py`
and `session-neighbours-integration.py` passed. Not run in an app.

## Android builds

Added the Android build target and runtime host CI artifact. AVOIN CI built and published the tester APK from source. The owner confirmed
the [Android download](https://avoin.audio/android/) works. Installation and
audio on a physical phone remain unverified.

## Android import

Merged the Android local socket alongside Windows capture selection. Three
transport and 23 shared WebApp tests passed locally. The emulator results
below are from the contributor. The local APK build remains unverified.

## Move one Device's playback by hand: /offset (2026-12-26)

`/offset 5` in a Device's Chat makes it play 5 ms later than now, `/offset -5` earlier,
up to 200 ms a step and in steps down to 0.01 ms. It changes that Device's
`output_correction` and is not sent to anyone. A later calibration that gives the Device
a correction replaces it.

Checked by recording a 440 Hz tone from an Android 16 emulator: 0.2 ms later, 0.4 ms
earlier and 5.2 ms later moved it that far in that direction, less a steady clock drift;
5.2 ms took about a second, without a gap. The tone shows 5.2 ms only modulo its 2.3 ms
period. Not checked on a phone.

## Android takes part in calibration (2026-12-26)

An Android phone said "This Device has no speaker to calibrate": `can_play()` refused
every Linux system, and Android is Linux to Erlang. The Android adapter also declined.
Now a phone with the engine plays its sweeps on the output in use and records with its
microphone, shared with a live microphone. The app asks for the microphone when a round
needs it; without it the phone only plays.

Checked on x86_64 emulators with Android 10 and 16. With the emulator's output fed back
into its microphone, both channels were heard on each; without that, none. Two Android 16
rounds failed because the speaker's timing jumped (26 and 58 ms). Their cause was not
recorded; later rounds did not repeat it, but with a busy Mac the emulator's audio clock
stepped by 15 ms. 723 unit tests and the simulated-room calibration test passed. Not
checked: a round on a real phone or with other Devices, or its accuracy.

## Android audio and private sockets (2026-12-26)

An Android app can now play a Session and send its microphone: an AAudio adapter,
`AudioEngine.kt` for what only Java knows, and the engine built by the bridge's
CMake file with `BA_AUDIO_ENGINE`. The bridge and engine connections are socket files
in the app's private folder. Without the engine an app says that it cannot play sound.
A crash is now passed on to the handler that was there before the engine's own, so
that Android writes its report too.

Checked in AVOIN's app on x86_64 emulators with Android 10 and 16, joined to a local
Session. Android's own mixer log showed the signal at the level that the engine's
meter and the phone's volume predict (-47.6 dB), silence during a call, and sound
with the screen off. About 40 s each: no late or missing packets; on Android 10 the
player repositioned twice, on Android 16 never. An injected 1 kHz tone reached the
other Device at the predicted level. Not checked: arm64, a phone, real latency and
synchronisation between speakers, Bluetooth, choosing an output, headphones coming
and going. iOS and Windows were not rebuilt.

## Android runtime host (2026-12-24)

Erlang starts inside a test app and answers `snapshot` over the bridge
on x86_64 emulators with Android 10 and Android 16 (16 KB pages). It shares
`ba_ios.erl` and `ba_beam.c` with the iPhone. This host has no
audio. The arm64 build links but has not run on a
device. Sessions, networking and background running are untested. iOS was not
rebuilt; the shared C file passes a syntax check on macOS.
See the [runtime host](../tests/Apps/Android/README.md).

## Live collection and audio controls

Live reads alternate recent samples and bounded history pages. The collector
resumes stream history by sequence and keeps the original batch timestamp.
Leaving the last Session shows stopping while audio shuts down. Mic and
speaker icons retain the direction of a pending change.
37 collector and 18 WebApp tests passed. The CLI module compiled.
Large Session throughput and app behaviour still need manual verification.

## Session report and native timing

Separated Session clock mapping, two-way probes, stream timelines, rate correction and error summaries. Clock filter tests passed on clean and congested simulated links. Selected native sources passed syntax checks on macOS.

Reports now show freshness, compact hover details, neighbour curves and expandable tables. The website build generates synthetic examples. Device labels distinguish duplicates using a short ID. Report and store unit tests passed. Browser appearance and live collection at scale remain unverified.

## A delay for each output

A calibration round now gives every output of a Device its own delay, and the
one playing applies. `ba_session_alignment` keeps them per Session by the
output's OS ID. The engine tells which output plays whenever outputs change
(the `choose_output` reply), also after a round, so a switch from Bluetooth to
the built-in speaker changes the delay too. An output without a delay plays with
what the OS reports, and Chat says so if another output has one. The delay
saved before this change goes to the first output seen after the update.

The calibration provider's answer may also map slot numbers to lateness;
AVOIN's solver does. An older provider still corrects the first output. An
iPhone now reports its route's port ID and its route changes.

The unit tests and AVOIN's simulated-room round, with a switch away and back,
passed. macOS and iOS sources passed syntax checks. No app build, no Windows or
Linux build, and no real speaker was switched. Build the engine and the Erlang
core together: an older engine does not tell its output.

## Playback-only calibration round

A Device without a calibration controller now runs its round in
`ba_calibration_playback`, separate from `ba_session_calibration`. What both
kinds of round share is in `ba_calibration_player`. Records are unchanged.
88 focused EUnit tests and the four-Device round test passed. A new integration
test plays such a Device in a simulated room: it is measured, records nothing
and keeps its delay. Not checked on real Devices.

## Speaker reach decided in Erlang

Adapters report the hardware's type (`device_type`: phone, tablet, laptop,
desktop or all_in_one) and `ba_calibration_player` turns it into `reach_mm`.
The distances and the Session records are unchanged, except that a Mac without
built-in speakers now counts as unknown, 150 mm instead of 200. The engine and
the Erlang core must be built together: with an older engine every Device gets 150 mm.

## Platform adapters

Moved reusable OS helpers to `adapters/shared/`. Volume observers stay
platform-specific. The bridge now encodes volume, route and interruption
notifications. Apple adapters share audio unit setup and disposal.
Volume key tests passed. Syntax checks covered the bridge, synth, room fixture,
macOS, both iOS host modes and the Linux adapter source on macOS.
No Windows or Linux build, full app link or hardware test for these changes.

## Native clock and null output

The synth and platform adapters share `adapters/shared/host_clock.h`. Tests can still
supply their own clock. Linux and the test adapter share the null output timer.
A macOS component check exercised both direct and wrapped null output.
Syntax checks passed for the synth, control bridge, macOS and iOS adapters
and the Linux adapter source on macOS. Linux and Windows builds remain unchecked.

## Native audio interfaces

The C++ hardware interface is now `Adapter` in `adapters/adapter.h` (formerly
`Shell`). Device and Session commands share `bridge/commands.cpp`. Erlang
commands are unchanged. Apple adapters share clock conversion and PCM format
setup. Capture startup failures and normal stops share teardown.

The macOS control test passed. Syntax checks covered macOS, iOS including
the broadcast host, and the calibration fixture. No Windows or Linux builds
or hardware tests.

## Native audio layout

Split command handling, transport, diagnostics, input and output management
and measurement out of `engine.cpp`. Session lifetime and real-time callbacks
stay together under the same read guard. The split preserved the public API.
The macOS native control test passed after the split. Other platforms and
hardware playback remain untested.

Grouped shared sources by responsibility and renamed the native OS bindings
to `adapters/`. System audio and microphone input share the transport sender.
The control test now uses a separate incoming SSRC to avoid monitoring its own
microphone. Control and measurement component tests passed on macOS, as did
the macOS adapter syntax check and iOS project lint. No app builds or hardware tests.

## BEAM Audio website

GitHub Pages now uses Actions. Both sites share the docs renderer, manual search
and src/Apps/styles/styles.css. The home page is in src/Website. Local builds passed.
The workflow still needs its first push and live verification.

## AVOIN build and documentation

The workspace build alias calls AVOIN/build.sh. Windows and Azure script help
passed on macOS. Both website modes generated 16 public docs pages and excluded
internal notes. The free preview notices and searchable source manual are in both builds.
Both passed locally. Search, filters and pagination checked against 4,010 entries.
No Windows build, website deployment or App Store URL change was made.

## Session calibration controller

The Session supervisor owns the optional controller. The existing core round
is still the default. Playback-only participants wait for a plan and request
speaker permission only. All 16 focused EUnit tests passed. Real playback
with the controller disabled and mixed builds remains unverified.

## AVOIN organisation

Moved the calibration provider and solver and Speaker layout into separate AVOIN feature folders. WebApp packaging, 20 layout tests and 19 EUnit tests passed with the core libraries available. Native builds and deployment remain unchecked.

## Local repair traffic comparison

Compared 580409d against its parent by swapping only ba_gossip_river in
temporary CLI copies. One run per version per workload using local Reception,
loopback ICE and five fully connected Devices. Sealed gossip send bytes,
excluding network headers and audio, before → after:

- 40 messages at 1/s over about 50 s. Total 181,382 → 182,210.
  Repair 8,664 → 10,506. All 160 deliveries in both runs.
- 80-message burst and a sixth Device joining about 4 s into a 42 s run.
  Original five senders only. Total 387,902 → 386,967. Repair 38,721 → 38,800.
  Both sent two offer frames (1,436 bytes) and all six retained all 80 messages.

No consistent savings observed. No injected loss or persistent divergence.
The late join required the entire history, so it did not test sparse differences.

## Fingerprint repair

Periodic checks advance past peers with a scheduled retry. Retries reuse
probe/2. Digest comparison and offer selection share sorted fingerprints.
72 gossip tests plus a temporary benchmark passed. With mock UDP and 1,000
signed chat records, median of five 40-mismatch batches fell from 3.09 to
2.92 ms per mismatch. An overlapping tick added 0 instead of 4,420 sealed
bytes. A necessary mismatch still sent four pages. No fleet-wide estimate.

## Typed stream controls

Refusals and duplicate/needed observations use atoms inside Erlang. Native
capture uses CaptureSource across engine and adapters. Valid wire values
are unchanged. 104 focused EUnit tests passed and 33 routing/host tests
passed after consolidating validation. Syntax checked core, native fixtures
and macOS, iOS and Linux adapters on Mac. Windows and live audio untested.

## Stream routing cleanup

Shared origin ordering, feed eligibility and alternate promotion. Reused
computed paths and updated only matching entries in freshness maps.
33 focused host and route tests passed. No live failover or load test.

## CLI monitor cleanup

Terminal formatting now lives in ba_cli_monitor_view. Refresh and retry
share one wait loop. The monitor no longer polls and archives chat.
25 focused EUnit tests passed. Live terminal behavior was not retested.

## Diagnostics cleanup

Gossip scheduling and read limits share one diagnostic classification.
Queue and stall sampling read individual process dictionary keys. The store
owns persistence policy and times the actual save. 101 focused EUnit tests
passed, then 71 gossip tests passed after moving the save decision. No load benchmark.

## Live reporting comparison

One local synth sender and two null listeners, 36 seconds off then 36 on.
Seven fixed changes each. Median CLI command through both confirmations
393/396 ms, max 564/447 ms. Neither listener added late packets or missing
frames. Seven playback jumps each phase coincided with seven changes.
Sampled device queue maxima rose from 1 to 20 (sender 4). The saved report
covered all three but only 29–32 seconds of the on phase for queues. A
supplementary export used unsupported streams --from-ms after the report
saved. Native counter snapshots cover both full phases. No audible or WAN test.

## Small local CLI Session

One synth sender and two null-output listeners passed the fixed response test.
In a temporary variant the second listener joined an active broadcast at 700 ms
without rejoining. Both followed 300, 900 and 400 ms within the one-second
test budget after CLI overhead. With no listeners the CLI ON AIR command
waited for a stream and timed out before the fixture could start listeners.
This does not test audible output or the app button.

## Audio controls before playback

The observer now accepts OS volume without a signal timestamp. The window receives speaker volume, microphone gain where available on Apple devices during capture, and fresh broadcast peaks. 29 focused EUnit and six store tests passed. Apple native syntax checked. Actual controls and playback still need device testing.

## Volume presses on a Device already at full — 2026-12-26

- The owner tried the volume keys on real Macs and iPhones: they work, except when the Device's own volume
  is already full. macOS reports nothing there, and holding an iPhone at 98 % did not help.
- Both now stay one whole step (15/16) below full. That 98 % still counts as the top step is a guess.
- `test_volume_keys.py` covers the counting. The change itself is not tried on real Devices yet. Presses
  much faster than about three a second at the top may still be missed on an iPhone, whose slider moves late.

## Anyone's volume keys move the Session's volume — 2026-12-26

- A volume key pressed on a Mac or iPhone, on air or not, now moves the Session's volume one step, as
  on Windows. The Session is told the new value, never the step. The older rule, where the last knob on
  air was the volume, is gone, and so are its records (`session_volume`, `volume_output`).
- Every Device plays at the Session's volume, its own knob on top. It is
  undefined until someone broadcasts, opens a microphone or starts a calibration; it then starts at that
  Device's own volume, told before the sound. Keys pressed before that move only the Device's own volume.
- Presses at the end of a Device's own volume count on macOS (it reports the unchanged volume again) and,
  while the app is in front, at the top on iPhone (kept at 98 %).
- Quick presses each count: a press used to start from the last value read back, so four could move two steps.
- The Sessions button did not redraw when only the volume changed: the page did not list
  `session_volume` among what it shows there, and the runtime did not announce the change.
- Checked with three simulated Devices (`session-volume-integration.py`) and `test_volume_keys.py`. Not
  tried: real keys on a Mac or iPhone, and Windows. Update every Device: older builds still follow a Mac's knob.

## Final pre-test check and priorities

Added one targeted smoke test using the real gossip GenServer and production
timers with mock transport. It drops the first comparison, observes an automatic
retry, then supplies a matching sealed reply. The actual deferred-work timer
processes that reply, cancels the retry and clears the startup greeting. The
single selected test passes, compilation succeeds and diff whitespace checks
pass. No further runtime patch was needed.

PLAN.md now puts small live validation first, reporting/load comparison second
and gradual Azure scaling third. New feature work is deferred until those
observations. No full platform build, deployment, physical-device test or new
Azure resources were performed in this pass.

## Recovery of incomplete retained Session state

A deterministic reproduction showed that the previous random repair window
could omit the Session name even with only 300 chat records. A received digest
also cancels the startup full greeting, including when inventories differ.
Together these leave current settings dependent on later repair rounds. This
reproduces a recovery weakness; the old Azure Device's exact cause is unproven.
The saved Windows report did not identify that Device by its Azure name.

Repair now offers the newest permanent Session-wide settings first. Other
current durable state and retained history have rotating shares of the existing
256-fingerprint offer budget, preventing fixed random subsets from repeatedly
omitting records. Names and settings still use their original signed records,
revisions and validation rules. Joining Devices' fallback display names remain
local to their join state; this investigation found no fallback-name publication
in the join path.

New paths and periodic checks initiate an observed comparison. Unanswered or
mismatched exchanges retain one retry timer per connected peer, with jittered
backoff from roughly one to ten seconds. An equal digest cancels it; path closure
or disappearance releases the peer's repair state. No new wire message, process,
service, dependency or neighbour-admission rule was introduced.

Optional `gossip_synchronization` in graphs and report JSON shows up to 32 peers
with comparison/repair status, local inventory size, last comparison and attempt,
last inventory change and next retry time. Extra peers are counted. A matching
comparison is local evidence against that peer at that time, not proof of global
Session completeness. Missing names alone do not trigger kicking/replacing
healthy neighbours. With no reachable holder of missing records, repair cannot
reconstruct them or know the entire Session's contents.

All 79 selected gossip/scheduler EUnit tests and 36 collector tests pass.
The reproduction failed before the repair change and passed afterward. Tests
cover lost first comparisons/offers, stale timer rejection, later state arriving
through a partial neighbour without rejoining, rotating history coverage, path
closure cleanup and graph/report metadata. Compilation and diff whitespace
checks pass. No live Azure run, platform build or full regression suite was run.

## Graph-backed stalls no longer duplicate chat diagnostics

Long scheduling, garbage collection and late-timer notices now stay in the
observation graph and ordinary runtime log without emitting debug chat lines.
Engine callback/packet/report-wait diagnostics retain their existing chat notice
because the graph does not yet contain a complete equivalent. Unrelated crash
and error notices are unchanged. The selected stall tests check graph events,
absence of duplicate chat messages and preservation of engine-only diagnostics.
All nine focused tests and diff whitespace checks pass. No live Session test
or platform build was run.


## Labelled slow operations in observation graphs

Selected synchronous paths use `ba_stall:measure/2` and record elapsed calls of
at least 250 ms as `runtime_stall` observations in the existing stream history.
Labels cover gossip packet processing, signing, durable-record saves, periodic
repair, remote reads, native-engine commands, ICE credential reads and ICE stop.
Each event carries module/function/arity, caller process, start time, monotonic
elapsed duration, threshold and queue sizes before/after. Tracked deferred items
are included in measured-call queues. Arguments, results and stacks are never
retained. A measured wait can be legitimate network latency or an OS prompt;
it does not itself establish a blocking bug.

Existing system-monitor long-scheduling and GC notices, and the observer's late
timer notices, also enter Session histories. Notification-derived starts are
explicitly estimated and queue readings are taken after notification. A notice
without known Session attribution is copied to active Session histories with
`session_specific=false`. It does not prove that every Session or process was
stalled. The timer warning now reports observer lateness without claiming that
every Erlang process waited.

Slow-trace rows are capped at four per second per Session. Skipped rows are
counted in `runtime_stalls_omitted` page metadata and the next emitted row's
`omitted` detail. Normal stream decisions are not rate limited. All rows retain
the existing rolling 10,000-event limit and graph identity. The report displays
slow events by default with labels and timing; compact summaries keep their
details. No new periodic upload or persistent trace file is created.

All 23 selected EUnit tests pass across stall reporting, stream history and
compact summaries. They cover fast results, slow results, original exceptions,
runtime notices, rate bounds, omission counts and summary metadata. Compilation,
report JavaScript syntax and diff whitespace checks pass. No live Session,
platform build or performance measurement was run.
Operation events are emitted when a call completes or raises. They do not expose
an indefinitely pending call in real time. Uninstrumented call sites remain
unlabelled; runtime notices can provide supporting evidence. No live queue spike
has yet been traced. The distributed-proxy notes now describe a shared result
contract, leaving execution choices to the proxies.


## Gossip scheduling, first increment

The gossip owner now defers incoming and outgoing report requests/replies and
repair exchanges into two alternating queues. Each holds at most 128 work
items. A timer processes at most four items per turn, at least 5 ms apart;
ordinary messages run between turns. Queued work older than two seconds or
from a replaced Session context is discarded. These are initial conservative
settings, not measured optimal limits. Excess and expired work is counted.
Session state, controls, ICE setup and timing folds retain immediate handling.
Periodic repair is deferred too; repair-outbox flushing sends only one frame
per callback instead of draining the whole outbox at once.

Incoming classification opens the existing authenticated Session seal and
peeks at bounded record metadata solely to select a queue. Deferred frames
still undergo normal signature, membership, payload, deadline and route checks.
Queue admission establishes neither a valid record nor peer liveness. Graph
reports carry optional `gossip_scheduling` counters for pending, processed,
dropped and expired work. The collector preserves them in report JSON. Existing
queue measurements include deferred items as well as messages in the mailbox.
No extra diagnostic request or persistent log file is introduced.

All 73 selected gossip/scheduler tests pass, including a real Session-setting
update overtaking a queued report, queue bounds, alternating service, expiry,
context replacement and graph counter validation. Existing wire-behaviour tests
now explicitly drain deferred work before checking its effects. Eight lane
tests and all 36 selected Python collector tests also passed. No live Session,
Azure load test or platform build was run.
The mailbox itself is not bounded by this change, and a single long callback
still cannot be preempted. Bulk loss is expected under pressure and remains
visible through counters and incomplete report coverage. Slow-operation graph
tracing is recorded as the next instrumentation step, not implemented here.


## Incremental join-history collection

After a complete first download, reports use a history ID and sequence cursor
for join history. The provider filters older immutable rows before transmission.
An unchanged history returns an empty page with its generation ID, while later
neighbour changes, leaves and joins are still retrieved. Join polling retains
its existing minimum one-minute cadence. Stream-history overlap is unchanged
because playback rows can grow after their first read.

The CLI exposes paired `inspect joins --after-seq N --history-id HEX` options.
Native reads accept the same cursor. A generation mismatch ignores the old
sequence and returns retained history; report reset handling clears the cursor
and rechecks history. Only a complete successful export advances the cursor.
Partial reads retain received rows and retry from the previous acknowledged
cursor. The provider marks a cursor preceding the global retention boundary;
this remains a warning, since other Sessions can occupy skipped join sequences.
An empty incremental reply with an old rollover flag is not counted as new loss.
Older providers without cursor metadata keep the existing time-based reads.

All 35 selected Python collector tests and 93 selected EUnit tests across join
history, inspection and CLI grammar pass. Compilation and diff whitespace
checks pass. No live multi-Device collection or platform build was run. Actual
bandwidth savings remain unmeasured. The F5 observation and partial-state
hypothesis for the unnamed Azure Device are recorded for plan step 4.


## Cancellation follows the local collection lifetime

Read-only CLI collection commands now watch their socket while waiting. A
closed connection stops the local waiter; the Session manager monitors that
caller and stops its collection worker. This applies to inspect, monitor,
Session reports, Device discovery and Session graphs. Submitted mutations keep
running when their caller disconnects.

Graph and parallel summary workers are linked to their collecting worker and
return results as messages before normal exit. Cancelling the parent therefore
stops the workers waiting for remote reads. Remote-read and Quiescence services
monitor their callers, discard abandoned state and cancel timers. Explicit
cancellation tokens also clean up call timeouts, including a read retried under
another request ID. Late blocks and stale timer notifications are ignored.
Normal completion removes the caller monitor and timers too.

All 28 selected EUnit tests pass across CLI endpoint handling, Session-worker
cancellation, admission, read deadlines, Quiescence and summaries. This includes
actual caller exits and simulated socket-close messages. The existing CLI
loopback endpoint test required socket access outside the sandbox. Compilation
and diff whitespace checks pass. No large live Session, end-to-end report
interrupt test or platform build was run. Native app/HTTP disconnect propagation
is not established by this CLI change. No remote cancellation protocol was
added, so replies already in flight and provider work retain existing expiry
behaviour. Distributed-request manifests and newcomer assignment are recorded
in PLAN.md as a future option.


## Shared runtime admission for collection

A supervised `ba_collection_limits` service now shares admission across report,
monitor and assistant requests through the same local Session origin. Each
Session scope allows three diagnostic remote reads and two Session collections.
At most 12 callers wait across this runtime, for up to five seconds, before an
explicit `busy` reply. Process monitors tie admission leases and queue entries
to their callers, so caller exits release capacity. Ordinary controls, chat reads and automatic
capability discovery bypass the diagnostic-read quota. Existing graph watches
already share subscriptions at the same interval; their lease policy is unchanged.

Admission happens before sending diagnostic reads or Session-wide collection
requests. A read's original deadline includes admission waiting. Graph worker
waiting accounts for the bounded admission delay. Summary and graph APIs
preserve overload errors, and monitor output shows collection/graph failures.
Monitor JSON includes active, waiting and rejected counts in `collection_limits`.
The limit is local to the runtime and Session scope. Independent origins still
add load, and incoming provider work has no new quota in this change. Admission
release cannot recall packets or cancel a remote request already sent.

All 36 selected EUnit tests pass across admission, remote-read deadlines,
Quiescence, monitor output and summaries. Tests cover caller death, queue bounds,
explicit overload, admission timeout and release after exceptions. Compilation
and diff whitespace checks pass. No multi-terminal live load, deployment or
large-Session test was performed. Distributed collection remains a design option
in PLAN.md, including source affinity and each collector's own Device.


## Bounded report collection, first increment

Each HTML/JSON report now allows three history readers. Live scheduling starts
at most one Device per second and leaves no waiting work in the executor queue.
A Device has one batch in flight and its histories are read sequentially.
Levels are requested before stream decisions and joins. Each live CLI export
has a 10-second deadline. One-shot reports use the same three-reader limit
and retain their 120-second export deadline.

Successful histories wait at least `--every`, with additional pacing based on
twice their last read duration. Joins wait at least 60 seconds. Failures back
off separately per history from 15 seconds to 120 seconds, with jitter. Only
due histories are queried. Graph refreshes are separate, at least 30 seconds
apart, with failure backoff and a 15-second CLI deadline. At most one graph
request runs alongside the three history exports in this report process.

Per-history `reads.collection` contains the last CLI duration, batch queue
delay and exported JSON byte count. These are local collector measurements,
not wire traffic measurements, and require no extra diagnostic requests.
Stopping live collection cancels active CLI process groups and joins workers
before saving. One-shot cleanup also cancels workers on interruption. Complete
output lines received before a deadline/cancellation remain available as partial
evidence. POSIX uses process groups; Windows uses taskkill for the process tree.

All 29 selected collector tests pass, including admission limits, retry pacing,
due-history selection, CLI completion and mocked POSIX cancellation. CLI help
and diff whitespace checks pass. No large live Session, real process-tree
cancellation or Windows run was tested. Limits are per report process, so
simultaneous reports or monitors can still add load. Runtime-wide admission,
explicit remote cancellation, completed-join caching and gossip priority remain
unfinished. Remote requests already sent expire using existing runtime rules.

## Silent signal versus absent playback evidence

HTML/JSON reports now classify each speaker reading against overlapping native
playback windows. A silent signal requires a speaker peak at or below the
display floor of -96 dBFS, a continuous playback window and received packets.
Signals above that floor, including quiet signals, remain measured signals.
Zero output volume is classified separately as muted. A known native fault in
any overlapping stream is shown as a playback fault. Missing meters, unknown
windows and continuous windows without received packets remain unknown.

JSON `playback_evidence` contains counts of classified samples and the evidence
at the report range's end. These counts do not estimate duration or fill gaps
between readings. End evidence becomes unknown when the latest level reading
is more than 2500 ms old, or the latest levels/streams read failed. The 2500 ms
limit matches the existing report chart gap convention. Earlier measured
evidence is retained. The HTML coverage table shows the end classification and
reason. Timeline labels no longer infer listening from the presence of a level
row. No classification establishes audible sound from a physical speaker.

All 22 selected collector tests pass, including silence, quiet signal, mute,
missing evidence, stale/failed refreshes and overlapping playback faults.
JavaScript syntax and diff whitespace checks pass. No live collection, browser
review, runtime change or platform build was performed. The compact runtime
`--summary` continues to provide its existing separate level/playback summaries.

## History resets and continuity across reads

The report collector detects history ID changes, including empty replies, and
rejects mixed-generation exports as successful reads. It retains existing data,
rewinds the next request to the report range and deduplicates replayed level
samples by generation and timestamp. Old-generation timestamps cannot advance
the new generation's cursor after a backward clock change.

Complete stream reads are checked for missing sequence ranges, including data
retained from earlier partial downloads. Join sequence numbers span Sessions,
so their gaps do not establish loss. Level retention truncation records the
requested and oldest retained timestamps. A gap in level sampling alone does
not establish collection loss. Retention boundaries are reported separately
from confirmed stream sequence gaps. All are diagnostic evidence, not proof
that audio was interrupted.

Per-history `continuity` exports preserve detection times, generation IDs and
gap boundaries. The coverage table shows persistent warnings after subsequent
successful reads. Each history retains up to 100 warnings and counts further
omitted notices. Historical warnings record what was detected at that time;
they do not claim a later retry can never recover the rows.

All 15 selected Python collector tests, JavaScript syntax and diff whitespace
checks pass. No live Session, browser review or platform build was run. Sparse
sampling and scoped join histories still cannot prove complete time coverage.

## Report coverage, first increment

HTML reports describe discovered Devices and received exports without claiming
complete Session membership or complete history. JSON now retains graph coverage,
graph receipt time and refresh errors. Each history retains its latest attempt,
last successful receipt time, requested cursor, latest page metadata and last
successful page metadata, including supplied history IDs and loss markers.
These are collector receipt times, not proof that source measurements are fresh.
Failed refreshes retain earlier measurements and their successful-read metadata.
The compact summary also reports an unknown expected Session total and explicitly
counts omitted failure details. Reachability is not inferred from discovery.

Selected checks passed, six Python collector tests, four EUnit summary tests,
JavaScript syntax and diff whitespace. No browser review or live collection was
run. Generation tracking and continuity checks are extended above. Explicit
silence classification remains unfinished in plan step 2.

The 25 December scale-test recovery and reporting plan is recorded in PLAN.md.
Reception server health was not captured. Report coverage was incomplete, and
the iPhone UDP error flood is confirmed without a confirmed crash diagnosis.
The first network recovery change is implemented below. Measurement reduction
and the remaining recovery work are still planned.

## UDP disconnect recovery

The iPhone runtime logs showed repeated `udp_error` / `enotconn` messages.
ExICE 0.16.1 logged each message while retaining the socket. The project ICE
adapter now stops the affected agent and closes its sockets through ExICE
teardown. The linked path owner releases the neighbour slot and requests
recovery. One notice is emitted per failed agent. Late errors from replaced
sockets are ignored. Gathering notifications racing termination also follow
the normal failure path.

All 18 tests in `swarm_direct_path_tests` pass, including injected current/stale
socket errors and existing network-change tests. UDP tests required socket
access outside the sandbox. No iOS build or deployment was performed. Physical
iPhone recovery remains unverified. Repeat Wi-Fi/mobile/Wi-Fi transitions with
speaker toggles and verify reconnection and absence of repeated UDP warnings.
The earlier app termination is not established as caused by this flood.

The shared ON AIR button acknowledges presses immediately and distinguishes capture, clock and approval waits. Node tests cover delayed replies. Native Mac click latency remains unmeasured.

Local platform builds now record source fingerprints. Session reports default
to temporary storage. Azure placement tests cover quota and memory limits.
Full platform builds and live VM placement remain unverified.

## A Device leaving the air no longer turns the next one up — 2026-12-25

- The Mac app was on air at 19 % and quit; Mac Web went on air seven seconds later. One iPhone played
  it at 100 % for four seconds, until a knob was turned; the other iPhone played it at 19 %.
- A closing capture loses its knob a moment before its stream ends, and the sender then reported
  100 %. A listener that caught that report took it for a turned knob, and kept it for the next stream.
- The sender now keeps the last volume it knew, and a Mac reads its knob before the first packet
  leaves. A change heard in a stream counts for 3 seconds unless `ba_session_volume` confirms it.
- Checked: the fault appeared in `session-volume-integration.py` once its simulated sound card took as
  long to close as a real one may (300 ms); with the fix, no listener left the set volume in three handovers.
- Not yet tried on real Devices. All need the new runtime and engine: the Device on air for the cause, the
  listeners so that no single report can do this again.

## Two Devices on one output count its knob once — 2026-12-25

- With the Mac on air at 19 %, Mac Web played about 24 dB quieter than the Mac app, through the same
  speakers. It applied the Session's volume, which is the Mac's knob, and macOS applied that knob again.
- A Device that plays on the output whose knob set the volume now skips it, for music and for
  calibration's sweeps. The Device on air tells the Session a hash of its computer and output
  (`volume_output`). On another output, such as a separate Bluetooth speaker, the volume still applies.
- Checked with simulated Devices: `session-volume-integration.py` has a fourth Device on the first one's
  output. Not yet tried: the real Mac app and Web UI. Only those two need the new runtime and engine.

## Mobile ICE and the local assistant — 2026-12-25

- A phone took 480.5 seconds to its first neighbour. Its log repeatedly
  reported ExTURN hostname resolution failures. Reception now warms the
  platform resolver for STUN on connect and TURN when credentials arrive.
  ExTURN client creation failed before and succeeded after native resolution
  in an isolated file-only OTP lookup test. No live cellular join verified.
- Built-in source manuals and owner Device API tools are shared by Chat and
  CLI. Runtime summaries include relay DNS failures and earlier chunk offsets.
  Chat starts listening on questions and stops after 30 idle minutes.
- 29 focused EUnit tests and 27 WebApp tests passed. AVOIN OTP compiled.
  No native app deployment, live model conversation or device battery test.

## Gossip traffic — 2026-12-25

- Relays skip the original author and stagger one-shot collection requests
  like Chat. A duplicate cancels the pending copy to its sender. Silent
  neighbours still receive a copy. Replies keep their existing return route.
- The 256-author forwarding table evicts one entry instead of resetting.
- 69 gossip and forwarding-tree EUnit tests passed. No live traffic, battery
  or collection latency comparison yet.

## Inspect coverage — 2026-12-25

Two live graphs covered 78 Devices. All advanced playback callbacks and packets over 35 seconds. Six added 384 missing frames each. Both summary reads covered only 51 Devices, exactly those within two hops including the reader. All six were one relay and its five active listeners. Each added two late packets. No other listener of the upstream provider added missing frames.
- Inspect now forwards a read once per relay, remembering its first incoming hop for addressed reply blocks. The reader uses one random ID for both request topic and answer correlation. Older readers retain their original fallback.
- 64 gossip EUnit tests passed including an intermediate relay with neither endpoint adjacent. No fleet deployment or live multi-hop validation. Only six local Devices remained at the next summary.

## One volume for the Session — 2026-12-25

- The last volume a Device on air set with its knob applies to every stream and to calibration's
  sweeps, on every Device ([ba_session_volume](../src/Audio/io/ba_session_volume.erl)). Audio is
  still sent as it is; the volume travels beside it. Before, each stream kept its own broadcaster's
  volume. Going on air changes nothing while another Device's volume stands.
- Only a Mac on air can read its knob. The other platforms set no volume: with only them on air,
  each Device plays at its own knob.
- Calibration no longer moves anyone's knob. It does not start below 5 %. A Device whose own
  volume is below 10 % takes part and warns in Chat. Devices without a speaker stay silent about it.
- Checked on a Mac with simulated speakers and microphones: `session-volume-integration.py` (two
  Devices on air, sweeps 6 and 12 dB quieter at half the volume, both limits), the calibration
  scenarios with and without AVOIN, wrong clocks, `/volume`, own-broadcast playback and backup streams.
- Not yet tried: real Devices, Windows, iPhone. At a low volume, distant microphones may not hear
  the sweeps; those Devices keep their old correction.
- Every Device needs a new runtime and engine. A new Device leaves older builds out of the rounds it
  starts, because they do not say that they have a speaker.

## Calibration is separate from the audio controls — 2026-12-25

- The record formats, playing the sweeps, the delay in force and the results between rounds are now
  four modules beside the round ([list](protocols/calibration.md)). The Session Device handler keeps
  only the volume knob, which `/volume` uses too. Records between Devices and Chat texts did not change.
- The delay has its own file, `session_alignment`. A correction saved by an older build is read from
  `session_audio` once. Going back to an older build after a new round loses the correction, so
  calibrate again then.
- Checked on a Mac with simulated speakers and microphones: 662 unit tests; the calibration scenario
  with and without AVOIN's solver; wrong clocks; settings requests; backup streams; a round with this
  and the previous build together, started by either; and a correction saved by the previous build.
- Not yet tried: real Devices, Windows, iPhone. Every Device needs a new runtime; the engine did not change.

## A wrong clock no longer counts as a late speaker — 2026-12-25

- After a real round the Devices were not in sync, although each held its place within
  0.1 ms. An iPhone's clock was up to 79 ms off and being corrected over five minutes; the round took
  that for lateness (about 50 ms too much), while music already follows the sender's clock. A ThinkPad
  was about 20 ms wrong the same way.
- Each Device now keeps its engine's clock at an even pace during a round and subtracts how
  far the sender's clock is from its own ([protocol](protocols/calibration.md)).
- The other large error, about 285 ms on the ThinkPad's Web UI, was an old correction: its start script
  did not run AVOIN's solver. Fixed in AVOIN; needs a Windows build.
- Checked: 662 unit tests; the calibration scenario with and without AVOIN's solver; and AVOIN's
  `calibration-clock-integration.py`, where three simulated Devices with clocks 140 ms apart got
  corrections within 0.1 ms of each other with nobody on air and 0.7 ms with a wrong-clocked sender.
- Not yet tried: real Devices. Every Device needs a new runtime; the engine did not change.
- Open: when the sender's own clock is wrong, all corrections shift together by that error. The
  Devices stay in sync, but one that missed the round differs from them by it.

## The report shows calibration and clock syncs — 2026-12-25

- Each Device records when a calibration round started, ended or failed, the correction
  it applied (before, after and the range when only that is known), the volume set for the round
  and every reading of UTC. They share the stream history, so nothing new crosses the network
  by itself.
- About once a second it also records the correction in force, how far playback is from its
  place, and the sender's clock with the round trip of that measurement. The engine tells the
  last three; playback itself did not change.
- The report has curves for these, shades calibration rounds and lists the events in a table.
  Level history no longer keeps `meter_age_ms`, to leave room in a reply.
- The first build of this (`844ea57`) could not stay in a Session: the recorder crashed
  just after joining and its restarts ended the Session. Fixed.
- Checked: unit tests, and three local Devices joined, stayed and recorded the clock values.
  Not yet tried: a real calibration round, phones or Windows. All Devices need a new
  runtime and engine.

## Calibration goes on without a microphone — 2026-12-25

- A Device whose microphone does not open tries again for about 4 s, then plays its
  sweeps without recording, so the others still measure its speakers. Chat says so and
  why. Before, it dropped out of the round.
- Checked: unit tests. Not yet tried on an iPhone or in a real round.
- Limit found 2026-12-25: such a Device keeps its old correction, and AVOIN's solver gives no
  lateness for its built-in speakers. The others only hear and compare how loud it is.

## AIs can read what a Session measured — 2026-12-25

- Each Device can summarize its own histories in a few kB (`ba_device_summary`), and
  `swarm_session_report` puts the answers together. `/ai`, `beamaudio ai`, the MCP
  server and `beamaudio report --summary` all use this one report. Each Device's Inspect
  setting decides. Unknown stays `null`.
- One text tells every AI how to look for a cause (`ba_assistant_tools`); the MCP server
  reads it from the Device. [The investigation guide](INVESTIGATING.md) has the
  long form for people and coding agents, and AGENTS.md points to it.
- The MCP server's `send_message` posts to Chat and runs Chat commands such as
  `/calibrate`, so an AI can test a theory. Experimental, as the owner decided.
- Checked: unit tests, three local Devices through `/ai`'s command path and the CLI, and
  the MCP server with a real client. A Device with an older build is listed as not
  answering, so all Devices need the new build. Not yet tried: a real `/ai` conversation,
  phones, Windows or a large Session.

## Calibration no longer reports a Device in the round as silent — 2026-12-25

- A starter said "goes on without everyone" and named an iPhone that took part and
  finished. Another member had every answer first and sent the plan; the starter got
  it before the iPhone's own answer, and looked only at the answers it held.
- A Device in the plan now counts as one that answered. The round itself was right.
- Checked: unit tests. Not tried in a real round.

## Speaker button while alone on air — 2026-12-25

- With Playback on Always, the speaker button was dark on a Device that was the
  only one on air, although it played its own broadcast. The button looked only at
  what other Devices offer, so it lit up again when a second one went on air. A
  press asked to open the speaker instead of muting it.
- It now follows the speaker's own running state (`speakerStatus` in
  `src/Apps/webapp/shared/device-state.mjs`). The rule was older than the gossip lanes:
  a local Session behaved the same with the code from before the graph and stream lanes.
- Checked: shared UI tests, and both rules on a local Session with a synthetic
  source. Not tried in the Mac app.

## Builds on GitHub and the Azure lab — 2026-12-25

- Each platform builds and publishes on its own, so one that waits does not hold
  up the others. mac and ios build only in a manual run with `apple` enabled:
  GitHub had no Mac to give and cancelled them. See [BUILDING](BUILDING.md#portable-builds).
- GitHub has compiled the Windows, Linux and Android builds of ac3f3db, which
  has every measurement below. That is compilation only: the Windows readings
  (output kind, effects, peak of all programs, processors) need a run on a real PC.
- The Azure lab, in AVOIN: new machines get the `avoin` release, the web UI is open
  to every address with both releases, an older core than main gives a warning, and
  `test-azure N` sets N Devices in each region of its list, all regions at once.
- Checked: the lab's offline tests, the compiled Azure template, and a preview
  of `test-azure 5` against Azure. No machine was created.

## Session report that keeps collecting — 2026-12-25

- `beamaudio report` makes the Session report. With `--ui` it keeps running, reads
  only what is new from each Device every ten seconds and serves the page on this
  computer; a reload shows the newest readings. Ctrl-C saves everything collected.
- A slow Device holds up only its own readings. One that does not answer at all is
  asked again after a minute. What it told before stays.
- `inspect joins|streams --since-ms` stops once older events are reached, so a
  repeated read does not download the whole history.
- Checked read-only in a real Session of four Devices, and by unit tests. Not
  tried for hours, in a large Session or on Windows.

## Processors, memory and network in the history — 2026-12-25

- About once a second each Device records how much of the machine's processors
  and memory all programs use, what the audio engine and the Erlang runtime use
  of them, and BEAM Audio's own traffic: audio and gossip, in and out. It stays in
  the Device's local history until a report asks for it.
- The Session report draws them on the same time axis as the Response time.
- The engine reads the OS (`adapters/shared/machine_load.h`) and counts media bytes;
  `ba_machine_load` adds the runtime's and gossip's own counters. Rates start from
  the second reading, and a counter that starts over leaves a gap.
- Traffic leaves out IP, ICE and TURN overhead. On iOS the engine and the runtime
  are one process, so both show the whole app's processor share.
- Checked: affected unit tests, macOS engine compiled and iOS syntax. In a local
  Session of three Devices the sender's audio out equalled what the two listeners
  got in, and processor use agreed with macOS. Windows and Linux were not compiled.

## Lanes by subject, and their queues in the report — 2026-12-25

- DESIGN 9, point 13. What was the road is now the Device lane, the main one:
  neighbours, paths, presence, bans and what no other lane is about.
- Rights and the wishes for them moved to the Session lane. The gossip core knows
  no rights any more: a topic can be an open request, passed on until its owner
  says it is handled.
- Private reads go by their subject: measured histories on the Graph lane, a
  Device's state, capabilities and logs on the Device lane. Answers go straight
  to the process that asked.
- Every lane's queue, and that of `ba_session`, is recorded with the levels, about four times a second, and
  the Session report shows the peaks and curves. Queues are not limited.
- Nothing on the wire changed.
- Checked: all EUnit tests and the dependency check; 15 integration tests with
  several local Devices; old and new Devices in one Session, either one as its
  creator; histories with queues read between local Devices. The report page was
  tried with invented queues. Not tried on phones, Windows or in a large Session.

## Output is unknown on a virtual sound card — 2026-12-25

- The loud ThinkPad played through a virtual driver that hardly follows Windows'
  volume, so the Output computed from that knob (-56 dBFS) was wrong.
- An output now has the kind `virtual` (Windows: a driver without hardware, or
  VB-CABLE; macOS: the virtual transport type). For it the engine reports the
  knob's percentage only, so Output is unknown in the Monitor and the report.
  Playback and the other measurements are unchanged.
- Checked: macOS engine compiled, iOS syntax, Monitor tests. Windows was not
  compiled, and no virtual output was tried.

## Gossip lanes for streams, the graph and what everyone follows — 2026-12-25

- DESIGN 9, point 13. Each lane is a process of its own (`ba_gossip_lane`)
  between gossip and the processes that do the work: chat, Session, streams,
  graph and playback. Owner code no longer runs inside the gossip process.
- The Session lane holds what everyone follows: Response time, Session name,
  silence, calibration volume and requests to every Device. The delay Watch
  left `swarm_watch` for `ba_delay_watch`, so delays do not share a process with
  the graph.
- The stream lane waits for the stream host: while the host is busy only the
  newest revision of each publication is kept, and expired records are dropped.
- The core no longer names graph, Response time, Session name or silence topics.
  How an answer finds its way back is a property a topic declares.
- Nothing on the wire changed: every topic's rules were compared with the
  previous commit's.
- Checked: all EUnit tests and the dependency check; one test kills every lane of
  a real Session. In local Sessions of several Devices: gossip, monitor, restart,
  privileges, bans, neighbours, chat, configuration requests, Response time, off
  air, inspection policy, calibration and stream backup. Old and new Devices
  shared a Session, with either one as its creator. Not tried on phones, Windows,
  or in a large Session.

## Chat is a gossip lane of its own — 2026-12-24

- First step of DESIGN 9, point 13. `ba_chat` now names its topics and checks
  their values; the gossip core no longer mentions chat. What was a special case
  there is a property a topic can have: staggered forwarding, records measured
  one by one, and how a record reads in the Monitor's trace.
- The gossip process only hands a record to chat's process, which reads it. Chat
  is supervised last: when it stops, only it starts again. Before, Response time,
  rating and the clock restarted with it.
- A restarted chat gets the last hour's lines back from gossip, this Device's own
  included. Notices this Device made for itself are not records and are lost.
- Nothing on the wire changed.
- Checked: all EUnit tests and the dependency check. One test runs a real Session,
  stops chat while it is stuck, and sees the lines return and every other process
  of the Session keep its pid. Not tried between Devices.

## Which output plays, and what the system adds — 2026-12-24

- A ThinkPad played loud while its measured signal was near -46 dBFS, and nothing
  told which output it used. Level history now records the output's name and kind,
  the delay inside it, and on Windows the peak of all programs together and the
  audio effects that are on (Windows 11; unknown before it).
- The Session report has an Outputs table and curves for the two numbers.
  Playback is unchanged, and builds from 3f2dca8 on can read the new history.
- Checked: affected unit tests; macOS engine compiled, iOS syntax. Windows was not
  compiled, and nothing was tried in a live Session.

## Playback measured all the time — 2026-12-24

- Playback was judged only around stream builder decisions: in a real Session a
  Mac had 115 s of missing frames and the report showed none. The stream history
  now measures every received stream from the counter reports it already gets, as
  `playback` rows that grow while nothing changes. No new network traffic.
- The rows also carry late packets and the broadcaster's volume knob, so the
  report shows the chain: source, sender volume, signal, own volume, output.
- Histories and graph reports from a newer build are read: what this build does
  not know is left out or passed on. The step to this build still needs every
  Device updated together, since older ones refuse new fields.
- The report counts neighbours out of the other Devices when they are fewer than
  the target.
- Checked: affected unit tests (100); the report page with real level data and
  made-up playback rows. Not tried in a live Session.

## Volume and output beside the speaker level — 2026-12-24

- The Speaker meter is read before the OS applies the output's volume, so it did
  not say how loud a Device plays. The engine now reads the knob once a second
  (`Adapter::output_knob`) and `levels` tell its percentage, mute and decibels.
- The Monitor has Vol and Output columns; level history and the Session report
  have both. iOS gives no decibels, so an iPhone's Output is unknown.
- Collected graphs carry the new fields and older builds refuse them: update
  every Device together this once (see the entry above).
- Checked: affected unit tests; a scratch macOS engine read this Mac's real knob
  (13 %, -41 dB), the same as Core Audio says. iOS passed a syntax check. Windows
  was not compiled. Not tried in a live Session.

## Session report for a time range — 2026-12-24

- `scripts/session-report/report.py` collects joins, stream decisions and levels
  from every known Device and writes one HTML page: coverage first, then a
  timeline, curves, neighbours, Devices and the decision log. See the
  [usage guide](../src/Apps/cli/README.md#session-report-for-a-time-range).
- Level history rows also keep this Device's own delay and the Response time in
  force. No added periodic traffic. Rebuild every Device and the collector.
- Checked on a live Session of six Devices. Affected unit tests pass. The delay
  and Response time curves were drawn only from made-up values: no running
  Device had the new build. Not tried with large Sessions.

## Stream decision history

Added rolling Session-local stream decisions and counter evidence, retrieved
with `beamaudio inspect streams`. Join and decision graphs share a reducer.
The native receiver identifies its lifetime and reports the untrained
silence threshold. Playback comparison is an estimate over adjacent reports.
48 focused EUnit tests passed. Erlang compiled, the CLI help and dependency
check passed, and the macOS C++ receiver passed a syntax check. No native
relink, live failover, remote load test or physical playback test was run.

## Join timing and connected neighbours

Added a Device-wide rolling log for 10,000 join, neighbour and departure
events. The current attempt travels with graph reports. Inspect can page
through retained history. Device and group graphs use the same join
observations and summary calculation. Level exports include Session ID.
Compiled and checked CLI help. 48 focused EUnit tests passed, including
crossings, owner exits, rollover, Session filtering, graph encoding and
overlapping groups. Live multi-Device timing and collection cost remain
unverified.

## Rolling levels and graph coverage

The Session observer retains up to 96,000 level replies. Inspect reads
bounded time ranges on demand. The CLI exports JSON Lines and checks
expected report counts separately from speaker meter availability.
Compiled and checked CLI help. 37 focused EUnit tests passed. A synthetic
three-meter table used about 22 MiB at capacity on the development Mac.
Live remote collection, physical output, sampling rate under load, and
large Session coverage still need verification.

## Playback investigation

A receiving Mac logged a roughly 62-second speaker callback gap around
an incomplete calibration. After restart the clock was synchronised and
callbacks advanced without new missing frames over a 14-second sample.
The user still reported silence. The output meter showed signal, but
physical playback and the cause of the gap remain unverified. The next
check is a time-aligned level comparison in the Phase 6 plan.


## Rolling Linux runtime

Linux builds independently on main pushes and publishes the bundled runtime
without waiting for Apple runners. Superseded commits skip publication.
Versioned SDK publication remains manual. The Linux build and publish-linux
jobs passed on 3fbef0f despite cancellation of the macOS job. No Azure
deployment was run.

## Session Silence

A Device holding on_air can send a short-lived immediate gossip action.
The receiver checks the author's advertised privilege, closes selected
captures and receiver paths, and ignores renewals of the stopped incarnation.
The microphone live switch is shared across Sessions. Broadcast stops use
the selected Session. Speaker stop precedes network disconnect.

Focused EUnit and WebApp preview tests passed, including duplicate delivery,
source selection, privilege denial and a new capture after a stop. A network
interface test passed outside the restricted sandbox. No live stop, acoustic
timing measurement, large Session or app deployment was attempted.

## Graph time and silent Inspectors

Graph reports now take the latest actual monotonic reading before converting
to UTC. A zero baseline had hidden updates on negative monotonic clocks.
Inspectors without a stream host check recent authorized publishers and
ignore paused or lapsed offers. Monitor replies can also identify a running
broadcast before publication gossip arrives. 47 focused EUnit checks passed.
Live observations used the previous builds. The Windows receiver's cumulative
missing-frame count stayed flat and its logs lacked per-incident timing,
so the original cause remains open.

## An allowed speaker stayed silent (2026-12-23)

After a user allowed the speaker, sound often never started. The settings process
told the audio Worker of a change before publishing it, so the Worker could read the
old consent and leave the speaker off. It is now told after the new value is readable,
for every setting. A unit test fails with the old order. In private Sessions of
command-line Devices on one Mac, most guests got no sound before and all six did
after. Not yet tried in the apps.

## Assistant queue, diagnostic access and measurement export

A waiting AI turn consumes new messages once. Cancellation holds the queue
until the provider cancellation request ends. Only owner turns can change
measurement recording. The assistant bridge summarizes Inspect log chunks
for both Chat and CLI. Older raw chunk replies are discarded by both.
The macOS build now compiles the Keychain helper. The gossip runner uses
one CLI export per stopped recorder and processes one JSON page at a time.
Regression cases added. Build and execution checks pending the owner's run.

## Current gossip measurements and local AI

The opt-in gossip runner uses the built CLI and signed record fingerprints.
Three local Devices delivered three probes to both peers. A separate
three-Device run passed loss and replacement. Five Devices delivered five
probes with 63 ordinary outgoing copies versus an estimated 80 for a flood.
These small tests do not establish large Session performance. The previous
patched priority comparisons and historical build extraction were removed.

Removed unused store, embedded monitor, stream wrapper and browser helpers.
Lifecycle calls still use the Session stream processes. AI Chat tests wait
for state changes and advance a mock clock for the timed listener.

CLI and local Main share private ChatGPT login and read-only diagnostics.
Core compiled. Targeted Erlang, Python and Node tests passed. A macOS
status check returned signed out. Two isolated web Devices served local AI
help without external calls. Browser authorization, live inference, native
credential writes and Linux/Windows credential adapters remain unverified.

## Repository checks and AVOIN maintenance

Core and product now run the naming check on their own files. Four focused
EUnit tests passed against existing runtime artifacts after replacing fixed
waits with process signals, observed results or a dated gossip fixture.
AVOIN preserves the Basic deadline across repeated background events and
filters Windows assistant choices. Settings and Device cards have separate
WebApp modules. Three Swift timer tests and 51 focused Node tests passed.
No full regression, visual review or packaged app run.

## Padded relay packets, and names of new Sessions (2026-12-23)

Cloudflare's TURN server pads channel data to four bytes, which RFC 8656 allows. The
Elixir library ex_turn dropped every padded packet, so a relay-only Device connected but
rarely got an answer. `scripts/place-elixir-runtime.py` corrects the library in every build.
Checked on one Mac with a private Reception and six ordinary Devices: 0 to 1 neighbours
before, 6 of 6 after. The audio engine's own library lost no packets of any size.
Not repeated in the apps or across two networks.

A created Session's name is now saved with its link; it was announced before the
link was saved and dropped. The saved name is only shown, never written to the Session.

## AVOIN assistant privacy and readability

Replies default to private. Sharing and listening require separate commands.
The WebApp supplies display names, simplifies reply formatting and extracts
limited error details from approved runtime log reads. Verification is local
to WebApp unit tests. Native provider and two-Device checks remain pending.

## Reception can use Cloudflare's relay (2026-12-23)

Reception can fetch TURN credentials from Cloudflare instead of signing them for
coturn. It is off unless both key settings are present, and new credentials are limited
per network address and in all ([guide](../services/reception/README.md#turn-relay)).

Checked on one Mac: 12 Reception tests; the packaged release starts; with a real key
two relay-only CLI Devices became neighbours, with a wrong key they did not. Deployed
to the public Reception later the same day and turned on: it offers Cloudflare's relay, and
two relay-only CLI Devices on one Mac became neighbours through it. Not tried
across two networks or in the apps.

## Library licences kept with the engine build (2026-12-23)

`prepare-engine-deps.py` writes each engine library's licence to
`builds/intermediates/engine-deps/licences/`, so that an app that links them can
show them. Checked with the iOS platform on a Mac.

## Settings remembered under Strict, and audio paused in place (2026-12-23)

`preset` takes `keep`, which remembers the present settings, also over a restart;
the preset `kept` restores them once. Without `keep` presets work as before.

`audio_lifecycle` now suspends or resumes this Device's audio in every Session,
not only the current one, and an app's page may call it. The Device stays a member.
An app can use both for a limited mode.

The web UI's Share and Join accept a web address that carries an invitation after `#`.

Checked: 599 unit tests, and `cli-audio-pause-integration.py`: a paused listener
stays a member while the others play on, a paused source goes silent, both resume.
Several Sessions at once were not tried.

## Links between different defaults, and Automatic after a handover (2026-12-23)

An invitation without a Reception address now always means
`wss://beamaudio.onrender.com/reception`, not the reading Device's configured
default, and only that address is left out. Links made so far are unchanged. Not
yet tried with two running Receptions.

When the Device adjusting Automatic left, the next one could keep the old value
for good: its warmup lasts 5 s and restarted when no newer report came, while
listeners report every 6 s. The warmup now waits for the next report. Before the
fix two of six local runs were still stuck after 100 s; after it all six
adjusted 56-72 s after the holder left. Most of that is the 60 s
`watch_delay` lifetime. The policy, and so the fix, is in AVOIN.

A web page whose files were moved or rebuilt under a running Device says to
restart the Device instead of "Not found."

## Quieter builds and tests (2026-12-23)

A clean build downloaded each Elixir library's own test and documentation tools,
one of them with a security advisory, and warned about every one. `build.sh` now
fetches only what the libraries run with (`scripts/build-tools/mix`); none of the
tools were ever in the apps. In a fresh copy six warnings remain in the core
build, all in the code of cbor and elixir_uuid. On Windows `build.sh` now uses
`scripts/build-tools/mix.bat` for the same reason, avoiding the Hex staging
rename failure on `ex_doc` inside `ex_ice`.

The native libraries' sources and work files are deleted once installed (171 MB
here). The macOS core release that nothing used, `test-app-ui.sh` and clean-up
for older builds are gone. `testall` prints CPU and memory only with `--verbose`.

## Requests shown at once, and builds after the rename (2026-12-23)

A wish for a privilege reached the grant holder at once, but with Ask it was
shown only when something else changed the Session: 18.8 s after joining with
two local CLI Devices. Now each stored wish or answer republishes the open
requests, and it shows in 0.8 s. A declined request leaves the list the same way.

The two failing core unit tests expected what the core no longer does alone:
an automatic Response time (AVOIN's) and following the volume without taking
part in calibration. `monitor --all` stops at once on Ctrl-C; its test had
inherited an ignored Ctrl-C from a background shell job.

The Android runtime skips the macOS metadata files (`._*`) in its OTP archive.
AVOIN's Swift module caches are per checkout path, so renaming a folder no
longer breaks the Mac build. Two Windows runtime names now say BEAMAudio.

## Phase 6 checkpoint

The paired commits are BEAM-Audio `561a07e` and AVOIN `8069d82` on main.
Both local branches matched their origin/main tracking refs before this
documentation update. The rename commits also contain the calibration
and response policy work below. No deployment was performed. Mixed CLI
response tests preceded the rename. The rename checks are listed separately.

## Version in every tool — 2026-12-23

`beamaudio --version` works; before, it was an error. The compile step stores
0.<commits> with the commit and build time it already kept in the application
(`src/ba_device.app.src.script`), so packages carry it. The CLI's help and status, Monitor, the minimal web page, the snapshot
(`version`) and the build scripts show it. AVOIN's number comes from its `scripts/version.py`.

Reception shows it on its start page, in `/health` and in its log (unit tests
passed). The MCP server reports it to its client; that ran only against
stand-ins for the `mcp` package, which is not installed here. AVOIN.exe gets it
as file properties; the resource has not been compiled. Reception was not deployed.

## Phase 6 — calibration provider — 2026-12-23

Working out delay corrections moved from `ba_session_calibration` to AVOIN. The
core asks an optional process registered as `ba_calibration_provider`
(contract). Without one, a
Device takes part in rounds and measures, but corrects nothing by itself.
`BA_EXTENSIONS` names applications to start beside the Device.

A new round no longer clears the earlier correction while it waits for an
answer. Before, the correction was 0 until another member had reported.

Checks: the simulated-room calibration scenario passed without a provider and
with AVOIN's. Unit tests: 598 in core with the same two failures as before
([PLAN.md](PLAN.md)), 17 in AVOIN with none. The macOS release assembled. The iOS
and Windows packages were not built, and no sound was played.

## Phase 6 — Strict for Basic — 2026-12-23

Approve for me, Trust everyone and Inspect of another Device stay in BEAM
Audio without restrictions (owner's decision). A first version that required
an AVOIN module for them was removed before any commit.

Strict now asks for the microphone, log downloads, location and
processing, and refuses requests to give rights or ban and requests to change
settings. A Device already saved as Strict follows the new meaning when it
starts. AVOIN's Basic UI hides the settings link and the preset choice.

Checked: 27 focused EUnit tests, 97 web tests, the browser regression test and
a rendered Basic home page. Two local CLI Devices on Strict passed an on-air
request and its approval, Inspect after approval, and consent from the speaker
and microphone buttons and for calibration. `/config` was refused under Strict
and asked under Ask. The full core suite (602 tests) ran before settings
requests changed from Ask to No, with the two known failures in
[PLAN.md](PLAN.md). No audio was played. No packaged app or deployment.

An AVOIN build with `AVOIN_TIER=basic` gives its packages Strict defaults.
Two new CLI Devices started from the generated files: Strict from the Basic
one and the unchanged master settings from the full one. The Windows, macOS
and iOS build steps that copy the file were checked for syntax only.

The saved Session and its link moved from the public master to
`device.local.config`, which Git ignores. The generated CLI, web and AVOIN
settings hold the same values as before the move; the Basic copy has no Session.

## Phase 6 — AVOIN name

Renamed the product checkout, apps, Xcode schemes, Swift package, WebApp,
CLI default and MCP launcher. The default CLI Device reuses its previous
state directory when present. Retained native identity and credential
services, app IDs, app groups and cross-version Windows locks.
Verified GitHub origin/main, repaired both linked worktree paths, compiled
core and passed ten CLI store and Device label tests. Built both web UIs,
checked test discovery in each directory, parsed Xcode projects and checked
scheme references. No native app build, publication or deployment.

## Phase 6 — Automatic Response time

Only builds with the response policy request delay reports as a writer
and propose automatic changes. Core retains manual settings, listener
thresholds and reports, election and revision checks. Automatic EUnit and
integration cases now live with the product. The OTP release assembled
with the policy and passed the core import and application dependency check.
33 core and 12 product EUnit tests passed. A local CLI sender with the
policy and two plain listeners followed all three fixed changes and five
automatic steps (0.12–0.30 s for automatic, after CLI overhead). A separate
core-only CLI test passed manual control to an on_air Device after the grant
holder left. Both used null audio. Automatic handover, repeated selection,
packaged app execution, iOS and Windows builds remain unverified.
No deployment.

## Phase 6 — Calibration participation and Windows tests

Session calibration now distinguishes a refused microphone from a missing
route. Speaker-only playback uses a separate native command and never opens
capture. Windows launcher and packaged web tests moved to AVOIN.
21 configuration and calibration EUnit tests passed. Native simulated
hardware covered playback without capture and missing routes. Core C++,
macOS and iOS syntax checks passed. Verified separate test catalogs.
No Windows execution, live audio round, release build or deployment.

## Headless Linux defaults

Verified the compiled settings reader with a staged Linux profile and the
shared master. Microphone and both calibration permissions and policies
were off, speaker stayed enabled and open Sessions were preserved. Checked
release script syntax. No Linux release build or Azure deployment.

## Product release assembly — 2026-12-23

The separate macOS product release resolves the prepared core applications
through relx. Assembly and dependency checks passed. The generated boot script
orders the Device before the product. Tested the empty product supervisor in
isolation. No packaged app launch, audio check or change to core timing.

## Runtime packages and deployment ownership — 2026-12-23

Moved lab provisioning, service units and tests to the product. Core owns
the common OTP 29 package, platform build workflow and Linux runtime.
Assembled local common, Mac and Android packages. The extracted common
and Mac inputs built the product UI and relx release, with no missing
application dependencies. Android OTP staging passed the static dependency
check. No Android host/audio, hosted workflow run, cloud update or release.
The current Reception routing and live service did not change.

## Standalone WebApp — 2026-12-23

The CLI defaults to builds/Apps/webapp/assets. The product launchers request
their own assets. Compiled the core and Cowboy service and verified that an
isolated idle CLI Device served the core page, modules and stylesheet, then
stopped it. No browser interaction, Session join or audio validation.

## Directory-based build and test commands — 2026-12-23

The parent runs core before product. Each checkout selects its own targets.
Product packaging consumes the prepared macOS release, iOS runtime and
Windows engine and web service. Test discovery follows source location.
Some core integration checks still require product artifacts. Checked
command dispatch and test listings only, without platform builds or full tests.

## Shared Session UI and project homepage — 2026-12-23

Moved the store, Device state, invitations, navigation, Session actions,
Share, audio controls and manual requests to src/Apps/webapp/shared. The
product retains preview, Devices rows and Response time controls.
59 targeted Node checks passed after fixing two missing imports. Product
UI staging and module imports passed. The core entry page remains unfinished.

Added a Pages introduction to protocols, CLI and WebApp. Retain the
existing /privacy/ notice while the product moves to its own host.
No site publication or App Store changes.

## First shared browser assets moved to core — 2026-12-23

Moved HTTP transport, DOM and control helpers, Session entry and its test,
Home/Share CSS and QR code with its licence to the web service tree.
The product UI build passed. Checked staged shared files, local module
imports and the Session entry test. No standalone core page yet. Native
packaging, Windows and live browser operation remain unverified.

## WebApp browser transport, audio controls and manual requests — 2026-12-23

Separated HTTP commands and events, broadcast, microphone, speaker controls
and manual request handling within the product. Syntax and stubbed command,
broadcast, consent and privilege checks passed. Browser reconnect, hardware
and live approval flows remain unverified. No transfer to core yet.

## WebApp Session commands and navigation — 2026-12-23

Product modules now handle Session selection, creation, joining, leaving
and page navigation. The entry point supplies the page list, persistence
and Chat focus. Checked Session entry and targeted command/navigation
cases with stubbed browser controls. No live Device, browser or build check.

## Product WebApp extraction started — 2026-12-23

Main and Share page handlers and shared control helpers are separate
product modules. Session list rendering, the join dialog, Share markup
and page-specific CSS are now separate from the product shell. The product
still owns Home copy, navigation and Session actions. No core UI transfer,
platform build or live browser check yet.

## Repository boundary review — 2026-12-23

Recorded a proposed extraction order in [the plan](PLAN.md). The HTTP
service already accepts an asset directory. The combined test runner still
requires a product checkout. Response time currently combines presentation
and automatic adjustment. Source review only, no migration or runtime checks.

## The map outlives partial rounds, and a clearer Space view — 2026-12-23

- The latest round sets the timing. The map changes only when a round measured at least
  the Devices it holds that are still here (`ba_session_audio:remap/2`); until then
  `calibration_results` gives it as `map`. Neighbours' readings are saved with the round,
  so a restart no longer empties the map.
- A Device that joins after a round is no longer told that it missed it. It still follows
  the starter's volume for up to an hour.
- Space view: built-in, Bluetooth and wired speakers differ in shape, colour and label.
  Devices are translucent. One without a position is faint and says so; before, it looked
  measured. Devices on one computer, known by the computer's name in their labels, stand
  together. The camera turns around what is in front.
- Checked with unit, web and browser tests and the simulated calibration
  (`cli-session-calibration-integration.py`). Not yet with real Devices.

## Three Sessions at once, and the router — 2026-12-23

- Three Sessions with three Devices on air: the owner's router lost its connection twice.
  The cause is not proven. This Mac sent about 8 Mbit/s (some six stream copies) when
  measured afterwards; three Sessions are estimated at 25.
- The iPhones were quiet mainly because the Mac's own volume, which its stream carries,
  was at 13 %.
- Open problems found: see "Several Sessions at once" in [PLAN.md](PLAN.md).

## ON AIR covers every Session that is on — 2026-12-23

- On air is now one wish of the Device (`ba_join:broadcast/1`), as the microphone and
  speaker already were. Losing the right in one Session stops it in that one only.
- Home shows the whole Session list. Selecting a Session chooses the chat, which now
  carries its name.
- Checked with unit, web and browser tests, two Devices in two Sessions
  (`parallel-sessions-integration.py`), and `cli-off-air-integration.py`. Not yet in the apps.

## Audio in two Sessions at once — 2026-12-22

- The owner played audio in two Sessions on five Devices at the same time: clean start,
  in time with each other. Late packets showed in one Session at first; at 23:33:50
  every speaker in both was playing.
- Dragging the Response time while on air in several Sessions sets it in all of them
  that this Device may change. Minus and plus still act on one.
- The Response time box has a scale and a line saying what the dots mean. Every
  Session that is on has the outline. Checked with web and browser tests only.
- `beamaudio` and the Monitor of Mac Web got no answer from about 23:34 to 23:37; audio
  was not involved. The Device answered local callers one at a time, so one stuck caller
  blocked the rest. Each now has its own process. What got stuck is not known.

## Battery, as reported by the owner — 2026-12-22

- iPhone XR: at least 6 h of playback with over 30 % left. The starting level and
  screen state were not noted, so this is no measurement.
- iPhone 12 mini: 97 to 74 % in over an hour of streaming on a walk: mobile data for
  most of it, Bluetooth headphones, cold weather.

## Invite the Devices of another Session — 2026-12-22

- The Invite page asks the current Session's Devices to another Session that is on:
  after a confirmation, that Session's link goes to the current Session's chat as an
  ordinary message, and nowhere else. The page shows any chat message with a
  `beamaudio:` link under the bell (Join, Dismiss) for an hour, unless this Device
  is in that Session or was after it was sent. No new record or message format.
- Checked with web and browser tests, and between two real test Devices.
- Used by the owner: every Device joined a second Session from an invitation, and is
  now in two at once. Audio in both at the same time is being tested.

## Colours with one meaning, and one Session on Home — 2026-12-22

- Red: everyone will get this. Green: I will get this. Grey: no activity. The app
  and the monitor follow it, silence (-96 dB) included. Errors stay red.
- Home shows one Session with its switch; with none known, the switch creates one
  named after this Device. A Device that knows no Session opens on Home. All
  Sessions are behind the wave button, first among this Device's buttons.
- This Device's buttons stay one group, under the name when it would be cut.
- Checked with unit, web, browser and the four Swift page tests. The owner has seen
  the page on Mac Web; the button wrap and the monitor colours not yet.

## Leaving at once, and controls that greyed out — 2026-12-22

- Leaving always took 5 s: the audio worker outlived the engine, asked the closing
  supervisor for a new one and was killed at its time limit. It now stops first
  (`ba_join`). `cli-mix-leave-integration.py` checks it.
- The web page's event stream was cut every 25 s by the listener's idle timeout,
  and the page showed its Device as offline for 2 s each time. The stream has no
  idle timeout now, and the page is offline only when it cannot reconnect. In the
  native apps one failed step no longer leaves the page offline.
- Sessions are named groups with an on/off switch, in one list behind the wave button. The Device returns only to Sessions left on; the page no
  longer starts the latest one. Saved Sessions keep their name (`swarm_saved_sessions`).

## Commands take plain words — 2026-12-22

- What to do, and to what, are words in every tool: `beamaudio stop Kitchen`,
  `beamaudio calibrate all`, `build ui`, `deploy ios`, `deploy azure status`,
  `testall list`. Dashes are only for optional extras; old spellings still work.
- Bare `deploy` prints its usage. `beamspace` needs no switch.

## Friendly approves everything — 2026-12-22

- Friendly now sets Approve for me and Trust everyone, so Wild did the
  same and is removed; a Device saved in Wild starts in Friendly. A Device already in Friendly keeps its old values until it is chosen again.
- Choosing a preset never opens the microphone: a mic button left on while the
  microphone was not approved is switched off.

## Calibration starts with those that answer; versions in the graph (2026-12-22)

- A silent neighbour no longer stops a round. After 8 s the starter plans it
  with those that answered and names the silent ones in Chat; other members
  take over 2 s apart if the starter is gone.
- Graph reports carry `build` (version, start time). Builds from before this
  reject such a report, so update all Devices together. `coverage.silent` tells
  when a Device that did not report was last heard.
- Open: on 2026-12-22 both ThinkPad Devices, on an old build, stayed connected
  but answered no Session message. Cause unknown.

## The Response time box shows measured delays — 2026-12-22

The slider is a fine-edged box with a vertical bar. Each delay this Device measures or hears
goes to the page as one `delay` event (`ba_view_stream`) and becomes a dot on a canvas: green up
to 90 % of the Response time, yellow up to it, red past it. Nothing stores them; loading the page
again clears them. A listener that has nothing to report sends nothing, so its dots are rare.

Checked: unit tests, `device-view-browser.mjs`, screenshots with made-up delays. Not checked: the
apps. The Mac and iPhone apps need the new `DeviceWebView.swift` too.

## Response time changes are heard at once — 2026-12-22

Pressing − or + used to throw away the measured delays and collect new ones: 5 to 9 s before
anyone heard it. The buttons change one Session-wide number, so the Response time is now
recalculated from the delays already known (`ba_response_time:recalculate/1`). Listeners say
their latest delay at once, also through a Watch (`swarm_watch`).

Checked with three CLI Devices, `cli-response-time-immediate-integration.py`: a step of
automatic reaches both listeners in 0.2 to 0.4 s, a fixed value in 0.15 s. Not checked: the apps.

## A Device that quits no longer turns the others down — 2026-12-22

Streams on air share the level (1/sqrt(N), below). When a Device quit, its player stayed open,
silent, and still took its share until the stream was given up: 10.1 s in the test. A stream
now counts only while its audio arrives: 0.5 s without any and it is out, and it is back with
the first audio (`Playback::absent_`). `audio_streams` shows the share as `mix_gain_cdb`.

Checked: `cli-mix-leave-integration.py` (0.9 s after the quit), `test_playback_step.py`. Not
checked: the apps. A Device on air that sends silence still counts.

## Hosts can ask every Device to change a setting — 2026-12-22

- **`/speaker external`** (or `system`) asks every Device to use an external speaker, past its
  OS default; the on-air right is enough. Bluetooth goes before others, displays last. An
  iPhone cannot follow: only iOS switches its speaker.
- **Chat commands**, for a Device that can give rights: `/friendly`, `/volume 85%` and
  `/config auto-approve: calibration, speaker` (also inspection, location, processing).
- **Own permission**, `config_requests` (Settings requests). On in Friendly, and wherever
  "Approve for me" is on; elsewhere each change is asked under the bell, every time. Nobody
  can ask for the microphone, for rights or for this permission.
- A request is a gossip promise kept for an hour, so a phone that slept still hears it. Each
  Device answers the host, who sees it in Chat. The host's own Device follows too.
- `ba_config_request` owns both records; `/volume` uses the calibration's volume path.
- Older builds do not know these records. Update all Devices together.

Checked: `cli-config-requests-integration.py` (three CLI Devices), unit tests. Not checked:
`/volume` on a real volume knob.

## Choosing a speaker, and sound that comes back — 2026-12-22

- **Choice.** A long press on the speaker button lists the outputs; the open list follows
  changes. The newest choice wins: when the person changes the OS default, playback goes
  there, whatever was chosen here. A default our own capture set does not count. A chosen output that is missing gives way to the default until
  it returns. API: `speakers`, `choose_speaker`. The choice is the setting `speaker_output`.
- **How.** A shell reports `outputs_changed`; `ba_audio_device` answers with `choose_output`;
  `DeviceIO::follow_output` moves the running output. A failed move is retried every second.
- **Windows.** The output used to open once and stay silent if its device vanished. It now
  moves, and never picks the virtual cable. Moving the default while on air re-routes capture.
- **iPhone.** iOS alone chooses the speaker; the list opens Apple's own. After a call or
  another app's sound, playback retries for 25 s, and again when the app is opened. In the
  background it may mix with other apps, because iOS refuses to interrupt them from there.

Checked: moving between a Bluetooth and the built-in speaker on a Mac, a missing choice, unit
and web tests; the iPhone code compiles. Not checked: Windows (not compiled), a real iPhone.

## Response time: a slider, and one automatic scale — 2026-12-22

- **Control.** The slider fixes the time (0-10 s, logarithmic). Minus and plus make it
  automatic, one step faster or safer each; the buttons colour with the step.
- **One parameter.** Automatic takes -4 to 4; each step doubles the safety margin and the
  lowest time (`ba_response_setting:margin_percent/1`). Fast is -1 and Safe 1, unchanged.
  Plain automatic (0) may now go down to 100 ms instead of 400, or it would be slower than Safe.
- Older builds reject the new steps (all but -1, 0 and 1), so update all Devices together.

## Calibration: one speaker, one correction; errors are red — 2026-12-22

- **One speaker, one correction.** The Mac app and Mac Web played the same Bluetooth
  speaker 31 ms apart, because its delay changed between their sweeps. Devices on one
  computer now share one value when every microphone places their sweeps at one spot.
- **Distance.** A separate speaker that cannot be placed was taken to be in the middle of
  0-15 m. It is now taken to be 2.5 m from the nearest microphone.
- **Not measured.** A Device that failed or missed a round is named, and tells its own user.
- **Errors are red** in Chat, the monitor and the bell list, which is now Notifications. It
  shows this Device's own errors; audio errors leave when the audio works.
- **Space** draws each Device as its usual card made solid. Nothing touches a box:
  `apart` in `space-layout.mjs` moves what would to the nearest free place, so a drawn
  position can differ from the measured one in the details. Lines can still cross a box.

Checked: unit tests, web tests, and Space in a browser with a made-up round. Not checked:
real Devices and speakers, iPhone.

## Off air is off air for everyone — 2026-12-22

- **A Device shown on air while it was not** (the ThinkPad): an app killed on air leaves
  its saved `publication:` promise saying on air, and nothing took it back at the next
  start. The stream host now gets its own old promises replayed and withdraws those
  without a source.
- **ON AIR blinking after "Take off air"**: taking the right left the Device wanting to be
  on air, so it waited for approval and would have resumed by itself. Now a right taken
  or refused also turns that wish off.

Checked: unit tests and `cli-off-air-integration` with real CLI Devices; the previous code
fails both of its cases. Not checked: the user's own Devices.

## A network change offers a relay at once — 2026-12-22

On a walk, the 12 mini lost Wi-Fi at 15:32:24.8 and its next audio connection
opened at 15:32:46.5. Each new connection tried direct routes first and could use
TURN only after a failure (the 2026-12-13 rule below). Now a network change marks
the Devices this one was connected to as needing a relay, for gossip and audio, and
every direct path gets a fresh ICE agent (a restarted one keeps the servers it began
with). First connections still try without TURN: the relay has only 41 ports.

Checked: unit tests for both roles and for audio; `session-neighbours-integration`
renews both ends with real Devices, without a TURN server. Not checked: a real
switch from Wi-Fi to mobile data, or how long it now takes.

Open: the 12 mini retried a direct path to the XR about every 80 s for the whole walk
without success, and some relay allocations were refused. The cause is not known.

## Calibration measures loudness — 2026-12-22

Session calibration now asks every Device to use the starter's volume and shows
how loud each one is, in dB against the middle Device. Nothing is corrected yet:
first repeat a round three times and see whether the numbers agree within 2 dB.
Rules: [calibration](protocols/calibration.md).

Checked: unit tests, and a simulated room where seats differ by 3 dB in speaker,
2 dB in microphone and start at different volumes: all took the starter's volume
and agreed within 0.5 dB. Not checked: any real Device, moving an iPhone's
volume (an unsupported use of Apple's slider), the Windows build, and phones
that adjust their microphone level themselves.

## A Device never plays its own microphone — 2026-12-22

An on-air Device plays its own system audio, but its own microphone would feed
back through its speaker. Nothing opened such a speaker before; now the engine
also refuses one, whoever asks. Other Devices still play that microphone, so one
in the same room can cause feedback through the air.

Checked: capture unit tests, and an engine whose synth stream was marked as a
microphone: it refused its own speaker while another engine played the stream.

## Reception is Erlang only — 2026-12-22

The Elixir layer on Phoenix is gone; `ba_reception_service` and
`ba_reception_socket` replace it on Cowboy, and `ba_reception_sessions` is
unchanged. Dependencies fell from 16 packages to Cowboy, Cowlib and Ranch.
The wire contract is unchanged, so Devices need no update. `SECRET_KEY_BASE` is
no longer used. Elixir stays for the Device runtime's `ex_ice` and `cbor`.

Checked: 11 tests; old and new servers side by side gave the same answers to 23
WebSocket exchanges (routing, errors, malformed input, size limits, flooding).
Deployed to the public service the same day (commit c7585e2): over the internet two
test identities authenticated, got relay credentials, found each other and
exchanged messages, also after 115 s idle. Not checked: Windows.

## A stream carries its broadcaster's volume — 2026-12-22

Replaced on 2026-12-25 by one volume for the Session (above).

While on air, a Mac's volume knob sets how loud its stream plays on every
listener, so two broadcasters balance by their knobs. See the
[engine README](../src/Audio/native/audio_engine/README.md). A listener's own knob still
affects only that Device. Older builds play the stream at full volume.

Checked: player and packet unit tests, and real engines with null output in a
scratch build. Not checked: a real Mac knob, or whether macOS taps the audio before
the knob (if not, it would count twice). Not built: iPhone and Windows broadcasters,
which still send full volume.

Idea, not started: a Session-wide volume that sets every Device's own output,
for example to full during calibration.

## The on-air right sets the Response time itself — 2026-12-22

Selecting Safe on a Mac failed with "The Device has not confirmed the response
time": the Mac held `on_air`, which allows the change, but only a grant holder
wrote it, and the only one had left. Fast had stopped adjusting for the same reason.

A Device with `on_air` or `grant` now writes the setting itself; the wish for it is
gone. One present Device adjusts Automatic, Fast and Safe: grant holders first, then
`on_air` holders, by lowest ID. It is present while its `watch_delay` record lives, so
the next takes over within a minute and then calibrates. Rebuild all Devices
together: older builds answer only a grant holder's delay request.

Checked in an isolated copy: 142 EUnit tests, and with real CLI Devices
`cli-response-time-rights-integration.py` (new; Safe set at once, adjusted 92 s after
the grant holder was killed) and `audio-backup-integration.py --automatic-calibration`.
Not checked: Macs and iPhones.

## The web app has no command line — 2026-12-22

`beamaudio --ui` is the one way to start the web app. Removed
`ba_device_web_cli` and the launchers that only served it, `src/webapp/run.sh` and
`run-windows.py`; with them went their `--preview`, `--device-record` and
DPAPI Device slots. The packaged Windows app still needs its own start: its host,
`os_windows_host`, now starts the Device and the web service, opens the app
window and stops the Device when that window closes.

Checked: compiled with warnings as errors, 9 web service tests, dependency check.
On a Mac with a stand-in browser, the host served its page, kept the identity
seed from the browser, stopped cleanly when it closed and reported a failed one.
Not checked: anything on Windows, including `launcher.c`, which was not compiled.

## LATE shows what happens now — 2026-12-22

LATE compared totals since the stream began, so it stayed on long after playback
recovered. The engine's owner now adds `late_share` to each speaker: the percentage
of packets that came late since the last push, a second ago. LATE shows above 50.
Reports carry the new field and older builds reject them, so rebuild all Devices
together. Checked: 51 focused EUnit tests. No live audio test.

## Stream routing

The former organizer handled essential discovery, selection and recovery.
These now belong to ba_stream_routing. The former feed tracked inputs for
one publication and decided when to hold redundant copies. ba_stream_route
now maintains that state and applies decisions. ba_stream_routing_optimizer
only proposes holds. ICE moved to network/ba_stream_ice. Stream keys and
addressed sends moved to ba_stream_format and ba_stream_gossip.

Compiled with warnings as errors. Dependency check passed. 36 focused EUnit
tests passed, including disabled optimization. With the optimizer absent
from the VM code path, 19 host and supervisor tests passed and duplicate
observations left both inputs active. No live audio test.

## Network and Session operations

Moved transport and UTC code into network and time. The Session adapter
handles signalling, event delivery and exclusion policy. Existing process
scopes and supervision order remain unchanged. Session operations now
resolve, validate and rename the Session. Records handle revisions.

Production compilation and the dependency check passed with 130 modules
in nine parts and zero upward calls. All 46 focused EUnit checks passed.
No live reconnect test, packaging or deployment.

## Device-local Session calibration and placement

Each Device saves its own measurement, role, optional XYZ position and
alignment under the stable Session ID. Rejoin publishes a signed spatial
summary. Space reconstructs the model from matching contributions and
offers local placement editing. A new round resets the position and keeps
the role. See [calibration](protocols/calibration.md).

The native renderer and Response time use the hardware baseline plus
the current Session's alignment. A previous automatic offset without a
Session ID cannot be assigned reliably and is ignored. Rebuild the runtime,
native engine and AVOIN UI together.

Production Erlang compilation passed with zero upward calls across 128
modules. All 99 focused EUnit checks and 18 Space layout tests passed,
including persistence across tab IDs, matching rounds, a full 128-slot
signed promise and shared axes from two observers. The native fake-shell
test passed with different Session alignments and a shared hardware offset.
No deployment, live multi-Device rejoin, audible playback or visual UI check.
Spatial roles currently describe placement only.

## Process ownership — 2026-12-22

Replaced Elixir Registry and its partition watcher with OTP global names
for Session roles. Device configuration now uses its local name directly.
Removed the name-prefix rule and exception list. Shutdown now reads the
shared tab view instead of matching maps against saved binary IDs.

Compiled the core in a separate test directory. All 26 focused EUnit tests
passed, covering concurrent names, restart and close, restored tab shutdown,
consent, join and stall reporting. Sandbox restrictions disabled mDNS during
the join tests. No deployment or simultaneous physical playback test.

### Shared Device audio

Moved the native connection and hardware ownership to the Device. Each
[Session controller](OTP_OWNERSHIP.md) retains its own clock, stream IDs,
event listeners and publication scope. Local calibration requires exclusive
access. Standalone test engines retain separate connections.

Core production compilation and dependency check passed (127 modules,
zero upward calls). All 14 focused EUnit checks passed. The native macOS
control test used a fake hardware shell, two clock offsets, identical SSRC
42 and 150/3000 ms delays. Both controllers received tagged capture events.
After either closed, the surviving capture advanced from 192 to 384 frames
on the same input. Last close released input and output. This checks configured
delay and callback routing. Audible timing, actual tab teardown, spatial DSP,
mobile recovery and hardware playback remain untested. No deployment.

**Handoff, 2026-12-20.** Route stability and Fast passed local checks.
The staged builds were isolated from the running Session. Deployment and
the [five-Device hardware check](old-stuff/2026-12-27/PLAN.md#five-simultaneous-broadcasts--2026-12-20)
remain pending. No new per-channel compensation or live `/sync` command
was implemented in this work.

## Fast counts the whole chunk an output reads — 2026-12-22

Fast settled at 125 ms while about 20% of the packets came too late on two
iPhones. Their output read 85 ms (4096 frames) at a time, the Macs' 11 ms. All of
a chunk must have arrived when it is read, but the needed Response time was
measured to the chunk's first frame: it said 56 ms where about 141 was needed.
`render_lead_ns` now runs to the chunk's end, for that measurement and for the
recovery deadlines. Readings rise by one chunk on every Device.

Checked: `test_playback_step.py` plays 512 and 4096 frames at a time with no late
packet at the Response time the player itself asks for (the old player had 875).
Not checked: iPhones with the new build. Not confirmed: that iOS reads larger
chunks because the screen is locked.

## Clock after sleep: read at once, and no hours-long wait — 2026-12-22

After a night of sleep a listener showed LATE and stayed silent. Mac Web's
clock was 676 s behind until its next five-minute reading, and an iPhone joined
in between. When the clock was corrected, the iPhone's player waited 676 s for
the timeline to reach its old position. The Mac's own player was 9.6 h ahead.

- `ba_clock` compares the OS wall clock with Erlang's clock every second.
  Erlang's stops during sleep, so a jump over 250 ms means the computer slept
  or its clock was set: it reads the time again at once and drops a query begun
  before the sleep. The system reading now uses the OS clock itself.
- A player still waits out a longer Response time, so nothing plays twice. A
  step back beyond 10.25 s (more than any Response time) is a corrected
  clock: it re-positions at once.

Checked: `test_playback_step.py` (new; fails on the old player), the clock and
capture unit tests, and the clock-recovery and self-listen CLI tests in an
isolated copy. Not checked: a real sleep.

## Mac: ON AIR follows the default output — 2026-12-22

A Mac left on air overnight sent silence. Its system tap was made on a
Bluetooth speaker, which disconnected while the Mac slept; the tap stayed on
it. The Mac shell now reports a changed default output, and the system capture
stops so that the audio Worker starts a new stream on the new output. A new
stream, because the sample rate may differ (44.1 to 48 kHz here).

Checked: the engine compiles without warnings and the capture unit tests pass
(scratch build). Not checked: a real output change on hardware.

## Test suite: four false failures gone — 2026-12-22

The owner's suite (54 passed, 4 failed) had four failures that were not about
the change being tested:

- `test_credentials.py` (the Windows app's own test) builds with MSVC. The
  runner now marks everything under `src/Apps/Windows/tests/` Windows-only.
- The MCP test needs the optional `mcp` Python module. Without it the test is
  now UNAVAILABLE with that reason, not FAILED.
- `cli-clock-recovery-integration.py` used the Automatic Response time. In the
  failed run the listener's rose to the 10 s maximum after the shift and
  every packet came late. The test now fixes 200 ms, like the other audio
  tests (3 of 3 passed).
- `session-ban-integration.py` failed in every suite run and on its own
  against the owner's 22:04 build. A banned Device sometimes never heard
  of its ban. A new record goes in full only to some neighbours, and the
  others get its fingerprint and ask for it (`ba_gossip_tree`). When the
  banned Device was one of those, nobody answered it and its paths closed.
  Now the Device a record is about always gets it in full
  (`ba_gossip_river:lazy/4`, unit test
  `the_subject_of_a_record_gets_it_in_full_test`).

Checked: 495 unit tests, layer check (0 upward calls, 127 modules), naming
check; the ban, gossip, membership and privileges CLI tests pass in the
test copy. The ban test passed there before the fix too, so the suite run
after your next build is the real check.

## iPhone: why the microphone would not open — 2026-12-22

In the night's rounds both iPhones sometimes dropped out with "iOS would not
open the microphone; another app may be using it". With their screens
unlocked and AVOIN in front, all five Devices took part: iOS starts
recording only while the app is in front. The message was a guess: iOS's own
error was thrown away (`try?` in `IOSAudioSession.swift`).

Now the iPhone keeps iOS's reason and says it plainly, for calibration and
for any microphone or speaker start:
- in the background (`cannotStartRecording`, `cannotInterruptOthers`): "Open
  AVOIN on this iPhone: iOS starts the microphone only while the app is
  in front";
- a call or another app with priority (`insufficientPriority`): said so;
- anything else: iOS's own description and code;
- no permission: the Settings hint, as before.

Checked: the engine shell and the Swift file compile for the app and the
broadcast extension (`-fsyntax-only`, `swiftc -typecheck`). Not yet seen on an
iPhone: needs `deploy --ios`, then a round with one iPhone locked.

## Gossip: a small front and its parts — 2026-12-22

`ba_gossip.erl` was 679 lines doing five jobs. It is now 330: the front the
rest of the system calls, grouped as records this Device makes, kept
promises, reads, and membership's calls, plus the process that holds the
state and makes this Device's own records. Its header lists every part:

- `ba_gossip_table`: the records held (newest per author, subject, topic),
  expiry, bans; reads from any process through ETS.
- `ba_gossip_receive`: a sealed message opened, its record checked, kept,
  handed on and forwarded; rejections counted.
- `ba_gossip_introduction`: neighbour searches, a few hops out.
- `ba_gossip_promises`: kept promises: not kept, lapsed.
- `ba_gossip_store`: now also saves this Device's own records and puts them
  back (was in `ba_gossip`).

`response_setting/2` was the only streams word in gossip; it is now the
general `observe/4`, an observation with the revision the caller chose.
Callers are unchanged: the front keeps every public name. Nothing on the wire
changed.

Checked: 494 unit tests; CLI and session tests `cli-session`,
`cli-session-memory`, `session-gossip`, `session-membership`,
`session-privileges`, `cli-chat-lines`, `cli-config`; layer check (127
modules, 0 upward calls), naming check, xref (no undefined calls). Not run:
audio tests, held while you calibrated.

## Chat: long lines in parts, assistant replies as debug lines — 2026-12-22

- **Long lines.** A Chat line may now be up to 12800 bytes. One that does not
  fit one gossip record (800 bytes of text) goes as numbered parts,
  `chat:<id>:<n>`, at most 16, each saying how many there are, cut only between
  characters. Receivers keep parts until all have arrived (at most 64 lines
  waiting) and then show one message. The web composer allows 12800 bytes.
- **Debug lines.** `send` takes `level: debug`: the line is shown only on
  Devices with debug messages on and is never run as a command.
- **Assistant replies.** The page posts each assistant reply as a debug line,
  `AI · <provider>: …`, cut to fit; the owner's questions are not posted.
  `/ai post off|on` switches it, and the listening notice says which.
  Debug lines never reach an assistant, so two cannot answer each other.

Checked: 493 unit tests (parts cut and joined in any order, a mismatched part
dropped, a full debug part still fits one record, bad part topics refused);
110 web tests (replies posted, `/ai post off`, a failed post never shows as a
failed answer, cutting to 12800 bytes); new CLI test `cli-chat-lines` and
`assistant-tools`; layer and naming checks.

## Device API: one table — 2026-12-22

Every command was named three times: the list an app window may send, 60
handler clauses matching the method as text, and the /ai assistant's index.
Now `swarm_device_api:commands/0` lists each once as `{name, who may send it,
read or action, what it does, parameters}`; `ba_maintenance_api:commands/0`
adds the CLI-only measurement and test commands in the same shape.

- Who may send it: `window` (app windows and the web page), `host` (the
  app's native host: network, background, engine restart) and `owner` (the
  CLI only). Each may send its own and those below: `methods/1`. The app
  bridge, the web bridge and the CLI ask it instead of keeping lists.
- The method becomes an atom once, at the edge; handlers are
  `command(ban_device, #{...})`, grouped as the table is.
- The /ai assistant's index is the window's commands minus three
  (`invitation`, and its own two), so a new app command reaches it with a
  description.
- New `swarm_device_api_tests`: names are unique and well formed; each caller's
  set holds the one below; every command in the table has a handler clause
  (read from the compiled module), so table and handlers cannot drift apart.

The method lists for window, host, CLI and the assistant were compared with
the old ones and are the same. Checked: 490 unit tests; web bridge tests;
CLI tests `assistant-tools`, `cli-config`, `cli-defaults`, `cli-synth-tones`
(maintenance commands) and `session-privileges`; layer and naming checks.

## Mix level: equal power and a limiter — 2026-12-21

With several broadcasts on air, a listener divided full scale by their count
(1/N), with a hard clip behind it. 1/N is only right for streams that add
exactly in phase; different content, or the same content a few milliseconds
apart (Mac and Mac Web on air with the same music), adds by power, so the mix
got quieter as broadcasts joined. Measured first through the CLI
(`cli-mix-level-integration.py`, synth senders and a recording listener):
two on air were 2.7 dB and four 5.8 dB quieter than one.

Now (`src/Audio/native/audio_engine/mixer/mix.h`): an equal-power share, 1/sqrt(N),
ramped as before, and a peak limiter at -1 dBFS in place of the clip,
instant attack and 100 ms release. The same test now measures +0.3 dB with
two and +0.8 dB with four, and four sample-aligned sweeps (in phase) peak at
-6 dBFS. The speaker's `levels` add `limit_cdb`, the limiter's deepest cut
since the last read, to see how often it acts on real music.

Checked: `test_mix.py` (the limiter holds four in-phase full-scale streams at
-1 dBFS and lets go after); `cli-mix-level-integration.py`;
`cli-synth-tones-integration.py` (one stream: tones at -12 dBFS and a flat
sweep, untouched); `cli-self-listen-integration.py`. Built on macOS only;
the iPhone and Windows builds use the same file.

## /ai assistant: every app command, actions only on the owner's word — 2026-12-21

The assistant had three fixed tools (Session graph, start calibration, last
results) and one round of them. Now:

- **Every app command.** `ba_assistant_tools` (edge, beside the Device
  API) lists each command the app window may send with what it does, its
  parameters and whether it reads or acts; `invitation` is left out, since
  its link lets anyone join. The assistant gets two tools: `device(method,
  params)` and `wait_for_chat(seconds)`, and the list in its instructions.
  New app commands need an entry there; a unit test fails otherwise.
- **The owner's word only, checked by the Device.** `assistant_tool` runs a
  call as the window's own command would, through `ba_sessions` in the
  page's Session tab. Reads run in any turn; an action in a turn not
  started by the owner's own `/ai` message gets `owner_only`, whatever the
  model was told. Others' Chat messages reach the model as information
  ("Live Session Chat from Device <id>"), the owner's as "Owner: …".
- **Steps.** The page loops: the model calls tools, sees their results and
  goes on, up to 8 steps, then must answer. Results are cut to about 48 KB
  per step. `wait_for_chat` is answered by the page with the messages that
  arrive meanwhile. Cancel stops the loop.
- **One spec for every provider.** The page fetches `assistant_spec` once
  and sends it with each question; OpenRouter, Ollama and ChatGPT in Erlang,
  and ChatGPT and Claude in Swift, turn it into their own tool format and
  return calls with arguments. The Swift fixed tool list (`AITool`) is now
  `AISpec`. Claude's tool input decoder kept only nested objects (strings
  and numbers became `[]`); it now keeps every JSON value.
- The model now sees Device IDs and addresses where commands return them;
  `/ai devices` and `/ai inspect` keep their local numbering.

Checked: 485 unit tests; new `assistant-tools-integration.py` through the
CLI (a ban from a Chat turn is refused and nobody is banned; the owner's ban
goes through); 108 web app tests; Swift `ChatGPTTests` and package build;
layer and naming checks. Not checked: a real provider answering with tools
(no live model calls were made), the iOS and Windows builds.

## Naming: gossip delivery and maintenance — 2026-12-21

Internal names only; nothing changes on the wire, so older builds still
talk to newer ones.

- Gossip delivery values, defined and explained once in
  `ba_gossip_record`'s `delivery()` type: `gossip` → `river` (through every
  node, kept and repaired), `neighbour` → `neighbours` (one hop, plural so
  it does not read as the `neighbour` topic), `addressed` → `path` (to one
  Device, directly or relayed). `setup` and `introduction` stay. Who a
  record is about stays its subject; who may read it, its seal. The wire
  frames keep `river`, `neighbour`, `control`, `relay`. The owner kind
  `addressed` stays: it says who a record is for, not how it travels.
- The receive dispatch matched on the old values in seven clause heads;
  all moved with the rename (a missed one would have rejected those
  records silently).
- `ba_developer_api` → `ba_maintenance_api`.
- COMMUNICATION, DESIGN and the stream setup page use the new words.

Checked: clean compile, 483 unit tests, layer check, naming check.

## Code structure step 6, first part: streams' own supervisor — 2026-12-21

The application split itself is held until a build needs to ship without a
part (PLAN, step 6). The prerequisite is done:

- `ba_streams_sup` (streams) runs the stream host, started on demand in the
  Session runtime. `ba_audio_sup:ensure_started` starts it first, so the
  order is as before: streams, then audio; at the end audio stops first,
  so the host still sees its sources go and promises them off air.
- Before, the host was `ba_audio_sup`'s first child under `rest_for_one`:
  a host restart stopped the engine, every source and media worker. Now an
  audio restart leaves the host and its state standing (its media workers
  stop, and it opens their connections again), and a host restart leaves
  audio running. Media workers already stop when their owner does.
- New test `ba_streams_sup_tests`: under a stand-in Session runtime, audio
  restarting keeps the host's pid; the host restarting keeps audio's.

Checked: clean compile, 483 unit tests, layer check (0 upward calls, 122
modules), naming check.

## Code structure step 5, second part: stream words — 2026-12-21

No behaviour change on the wire.

- Stream ideas with audio names renamed: `audio_paths` → `standbys`, the
  `receive_audio` contract → `subscribe`, and the messages media workers send
  the host → `media_signal`, `media_transport`, `media_input`,
  `media_input_closed`, `media_fresh`, `media_measurement`; the engine's
  start is `payload_ready`. `ba_stream_payload`'s header lists them as part
  of the interface.
- The payload names the broadcast source (`broadcast_source/0`: audio's
  `default-output`); the host no longer spells it.
- Two references across layers that the layer check cannot see (messages,
  not calls): the clock (session) sent `audio_clock_ready` to the stream
  host by name; it now notifies `clock_ready` and the host subscribes.
  The host asked gossip for `audio_publications`; gossip now replays any
  topic prefix (`{replay,<<"publication:">>}`).
- Decided: failover between connections stays in streams (see PLAN).
- Two tests built the host without the published-state group it now joins;
  they start it, as other tests do.

Checked: clean compile, 482 unit tests, layer check (0 upward calls),
naming check.

## Code structure step 5, first part: no upward calls — 2026-12-21

No behaviour change.

- **`ba_stream_payload`** (streams) is what a stream carries, behind one
  interface: start a media worker, the running workers, whether the payload
  is installed, its event process, keep the output open, measure delays,
  the calibration correction, primary progress, and which connections feed
  a stream. The Device names the module in its application environment
  (`stream_payload`), as it names gossip owners. `ba_audio_payload` (audio)
  answers with the audio supervisor and engine.
- The builder, Response time and input routing call it instead of
  `ba_audio_engine` and `ba_audio_sup`. The layer check finds 0 upward calls
  (was 4) and its baseline is empty.
- `ba_audio_feed` → `ba_stream_feed` (which connection plays, standbys,
  failover) and `ba_audio_route` → `ba_stream_route` (ICE config, network
  changes): neither is about audio.
- A unit test of stall failover took any message from the shared test
  process. A gossip test's late `{forward,…}` messages reached it once the
  timing moved, so it now takes only the engine's replies and its recheck.

Checked: clean compile, 482 unit tests, layer check (0 upward calls, 121
modules), naming check.

## Step 4: protocols written down — 2026-12-21

[docs/protocols](protocols): joining a Session, stream setup and the
calibration round. Each is one page with the steps, who sends what and the
rules. They are linked from PROTOCOLS.md. Checked against the code. The
calibration wait was corrected to 20 s from opening audio, not from the
round's start.

## Code structure step 3: the rest of step 3's moves — 2026-12-21

No behaviour change.

- **Host → builder.** Setup and teardown still in `ba_stream_host` moved to
  `ba_stream_builder`: which connection a worker carries
  (`connection_of/2`), the engine's endpoint signals, connection info for
  the graph, playback on and off, following a publisher's pause, closing
  the providers of a rebound source, and teardown when a contract ends.
  The host is 550 lines, the builder 397.
- **`ba_audio_trace` was in base but half of it was audio.** The incident
  record (format, validation, text, where incidents go) is `ba_trace` in
  base, used from every layer. `ba_audio_trace` moved to audio diagnostics:
  it samples the engine's report and writes the periodic audio summary.
  `ba_app` registers that summary with `ba_trace` as it already registered
  the sink, so `ba_chat` asks `ba_trace:report/4` and no longer reads the
  audio handler's or the connection stats' published state.
- **MCP under assistant.** `src/mcp` is now `src/Apps/assistant/mcp`: it is how a
  desktop AI client reaches a Device, next to the AI inside AVOIN Chat.
  Its alias, README and paths followed.

Tests: chat's healthy-interval test registers the real summary writer (it
would otherwise pass without checking anything), and a new test covers
registering a summary writer.

Checked: clean compile, 482 unit tests, layer check (4 known upward calls,
119 modules), naming check (582 files). Suite: see below.

## Code structure step 3: the stream receiver in three parts — 2026-12-21

No behaviour change, nothing changes on the wire. `ba_audio_receiver` (1078
lines) and `ba_feed_search` (212) are now:

- `ba_stream_host` (602): the process. Holds the state of this Device's
  streams, receives every message about them, answers readers, keeps
  publications, offers, lapses and contracts, and hands work to the other two.
- `ba_stream_builder` (317): sets up and tears down streams and connections
  on both sides: `listen:`/`stream:` and resending, admitting or refusing a
  listener, finding the source (own or relayed), starting and stopping media
  workers, closing. It decides nothing: a refusal closes the connection and
  goes back to the host. It is the only part that starts media workers or
  talks to the audio engine, so the known upward calls into audio moved here.
- `ba_stream_organizer` (480): decides. The feed search moved in; it chooses
  the playing connection and the standby, defers a Device that refused or
  timed out, retries, promotes the standby, and opens a subscription again.

Calls go one way: host → organizer → builder, host → builder. A connection
is one stream from one neighbour. A relay is a listener and a provider at
once; the listener's steps are the same either way.

Checked: clean compile, 480 unit tests, layer check (4 known upward calls,
118 modules), naming check (581 files). Full suite in the separate test
copy: 50 passed, 5 need Windows, 4 failed. Peer admission timed out joining
while the Mac was at 100% CPU with no free memory, and passed twice alone.
The other three fail for setup reasons only: the MCP test runs under system
Python, the copy has no `.git` for the naming check, and the Windows
credentials test is not limited to Windows.

## Code structure step 3, native first cut — 2026-12-21

No behaviour change. The engine's one 190-line `command()` is now four
area functions, tried in the same order as before: `clock_command` (setup,
clock map, output correction), `measurement_command` (local measurement,
audio devices), then the "measurement in progress" guard, `stream_command`
(connections, speakers, captures, routes) and `diagnostics_command`
(statistics, levels, fault injection). An area answers `discarded` for an op
that is not its own. The local measurement's analysis (impulse response per
slot and microphone channel) moved from `local_measurement.h` to
`measurement_analysis.h`.

Checked on macOS only, in the separate test copy: the engine, synth and
analysis build with no warnings; the macOS engine checks (5), session
calibration, self-listen, output keep, synth tones, measurements, clock
recovery, the calibration engine and the four-Device audio backup pass.
iOS and Windows compile the same files but were not built here.

## Code structure step 3, second part: split by job — 2026-12-21

No behaviour change intended; one regression from step 2 found and fixed.

- **Fixed: muting the speaker did not reach audio.** Step 2 made
  `audio_changed` a published-state notice and removed the Device handler's
  cast clause, but Device settings (`muted`, `mic_live`) and Device config
  still sent the old cast, so a mute or microphone change waited for the next
  unrelated change. Found by `cli-output-keep` and `cli-self-listen`. Both now
  call `ba_published_state:notify_all/1`, which tells subscribers in every
  Session scope (settings live outside any scope); base no longer names the
  Device handler.
- `ba_speaker`: start, move and stop an engine speaker at the Response time.
  Received streams (`ba_media_session`) and an on-air Device's own broadcast
  (`ba_audio_capture`) both use it.
- `ba_synth`: starting the synth for a local input and playing at a Session
  time moved here from capture.
- `ba_feed_search`: the receiver's neighbour feed search (`seek:`/`feed:`,
  paths) moved out of `ba_audio_receiver` (1271 → 1080 lines).
- `ba_gossip` (1125 → 677 lines) keeps the state and the record handling:
  - `ba_gossip_river`: records everyone keeps, forwarding, fingerprints,
    digests and repair, greeting a new path;
  - `ba_gossip_send`: to one Device, all neighbours, a relay or Reception;
  - `ba_gossip_seal`: who may read a message (signing stays with the record
    rules in `ba_gossip_record`: who said it);
  - `ba_gossip_heard`: counters and when each Device was last heard
    (`heard/0`, `connections/0`, `device_activity/0`, `transport_stats/0`...
    moved here from `ba_gossip`).
- `ba_developer_api`: the CLI-only measurement and test commands
  (recording, synth, analysis, output correction, stream statistics, fault
  injection) moved out of `swarm_device_api` (421 → 314 lines).

Checked: scratch compile, layer check (4 known upward calls, 117 modules),
480 unit tests, and the full default suite in a separate copy of the
repository with its own build folder: 51 passed, 5 need Windows. Three
failed for reasons outside this change: `src/mcp/test_integration.py` runs
under the system Python, which has no `mcp` package (it passes with
`builds/Apps/mcp/bin/python3`); `naming-check.py` needs git (it passes in the
repository); `Windows/tests/test_credentials.py` reads `ProgramFiles(x86)`,
so it fails on any non-Windows host. The first suite run, before the fix,
failed `cli-output-keep` and `cli-self-listen`; both pass after it.

## Code structure step 3, first part: four upward calls left — 2026-12-21

Known upward calls 15 → 4; the four left are streams calling the audio engine,
for step 5. No behaviour change, except that the connection report is now
built when asked from the published sections (its `at_us` is when a section
last changed) instead of being patched inside the store on each publish.

- `ba_local_graph` is only the published-state store and moved to base; the
  report is `ba_connection_map:snapshot/0`.
- The delay Watch sends `{folded, Child, Summary}` to the process that called
  `want_delays/0` (Response time's writer) instead of naming it.
- `ba_device_permission` moved to the session part; `revoke/2` moved into
  `ba_device_config`, its only user.
- `ba_sessions` gets the module that answers commands from its supervisor
  (`swarm_device_api`), instead of naming it.
- What this Device answers Session-wide collections and private reads is the
  Device's: `swarm_monitor` (`answer/1`, `encode/1`, `decode/3`,
  `valid_capabilities/1`) and `ba_inspection` (`valid_read/1`,
  `answer_read/2`, `check_reply/2`), named by the application environment
  (`session_reports`, `private_reads`; read with `ba_settings:component/1`,
  like `gossip_owners`).
- `ba_diagnostics` reads Inspect consent from `ba_device_config` directly.

Checked: scratch compile, layer check, 476 unit tests.

## Code structure step 2, second part: gossip owners, Response time split — 2026-12-21

Known upward calls 23 → 15, no behaviour change on the wire. The gossip core
no longer names the parts above it: `ba_gossip_owners` lists them (application
environment `gossip_owners`), and each names its own topics with one of seven
kinds the core defines (promise, neighbour promise, neighbour once, report,
command, result, addressed) and gets what arrives. Owners: `ba_stream_gossip`
(publications and stream setup), `ba_response_time`, `ba_rating`,
`ba_playback_control`, `ba_session_calibration`. Topic names are unchanged.
An unknown topic fails as `{unknown_topic,Topic}`.

The Response time setting (values, who may write it, the Session record) is
now `ba_response_setting` in the session part; `ba_session` publishes it as
`response_control` published state, which `ba_response_time` subscribes to.
Measuring and Automatic stay in streams. The presentation time (clock plus
Response time) is `ba_response_time:presentation/1`; the clock status shown
with its policy is `ba_response_time:clock_status/0`. `ba_rating` moved to
streams; `ba_measurement_sources` to the Device part, passed to
`ba_measurements` by the Device API. Checked: scratch compile, layer check,
476 unit tests.

## Code structure step 2, first part: 13 upward calls gone — 2026-12-21

Known upward calls 36 → 23, no behaviour change. Lower parts no longer call
the Device handler to say audio changed: they announce `audio_changed` or
`audio_input_changed` with `ba_published_state:notify/1`, which the handler
subscribes to (the same mechanism the web views use). `blocked/1` and
exclusions moved to a new session module, `ba_exclusions`; audio consent,
capability and the unavailable list to `ba_audio_controls`; the stream
contract id to `ba_subscription`; `ba_device_label` (settings only) to base;
the session part forgets its own gossip records instead of the base store
doing it. `ba_device_state` keeps only configure, snapshot and privileges.
Three tests that impersonated the handler now subscribe to the event.
Checked: scratch compile, layer check, 476 unit tests.

## Code structure step 1: folders match the parts — 2026-12-21

The Erlang source moved into one folder per part, lowest first: `base`,
`session`, `streams`, `audio`, `device`, `assistant`, and the edge
(`bridge`, `cli`, `src/Swarm/` root). 76 files moved, none changed; the master
`device.config` moved with its configuration modules to
`src/Swarm/base/configuration/`, and every build script, the Xcode project and the
docs that named a moved path were updated. The layer check now reads a
module's part from its folder instead of a hand-kept list. Its known upward
calls are 36: eight disappeared (neighbours and gossip are one part), twelve
that one layer hid now show (streams calling the engine, session calling
Response time); they are step 2's and step 5's work list. Checked: a scratch
compile, the layer check against it, and 476 unit tests. Not checked: the
owner's builds (CLI, web app, macOS, iOS, Windows) and the CLI system tests.

## Milestone: Session plays in sync by ear — 2026-12-21

Owner's hardware test, after the Response time fix: three calibration rounds
in a row, all Devices on air (Mac with Bluetooth speakers, two iPhones, one
with a Bluetooth speaker, ThinkPad). Playback sounded within about 10 ms of
fully in sync, by ear. Next: timing signals during playback (PLAN step 5
item 6) to go below a millisecond and stay there.

## Automatic Response time includes the output correction — 2026-12-21

With calibration's corrections applied, the Mac's Bluetooth speakers went
silent under Automatic and played again at a manual 3 s. A correction of
~300 ms plays each frame that much earlier, so frames must arrive that much
sooner, but the engine's measured need left it out and Automatic stayed too
low: every frame was late. Each Device now adds its positive correction to
the need it reports (`ba_response_time:measurement/1`). Unit tested; not yet
checked on hardware.

## Readings that do not fit, and engine review fixes — 2026-12-21

A separate speaker's readings that do not fit the others are now left out:
in a fit, one more than 3 ms off; in a range, the latest reading while the
readings span more than 15 m allows (a reflection detected instead of the
direct sound arrives late). Round DECE2417 had reversed ranges for both Mac
Bluetooth outputs (the 12 mini heard the left channel 80 ms late, the right
14 ms); with this its estimates are +257 ms (Mac Web, was +287) and +294 ms
(Mac CLI Device, was +324). Unit tests add a 60 ms reflection with 3 and 5
microphones.

Engine: `LocalConn` packets use a packet-thread queue and `Ice::push` is
lock-free again; `report_due_` is atomic; test loss has its own generator.
Compile checks only.

An on-air iPhone no longer plays its own broadcast: the original keeps
playing and the copy was heard as an echo. A member that fails before a
round starts is counted out instead of stopping it. An on-air iPhone's
calibration error now says the broadcast extension cannot use the
microphone, not that permission is missing.

## iPhone built-in speaker sweeps at the wrong rate — 2026-12-21

In the first round with Bluetooth, the 12 mini's built-in speaker (played
after the silent-slot switch) was heard by no one else, and by itself at
423 and 733 ms. The 310 ms between its two slots is 3.5 s x (48000/44100 -
1): its sweeps played 9% slow, stretched past detection. After the switch
the same output unit plays them, but their rate came from the session's
current rate, not the rate that unit was opened with. They now use the
unit's own rate. iOS compile check only; needs a round on the 12 mini with
Bluetooth to confirm, where its built-in speaker should be heard by every
microphone and give the 4th microphone position.

## Bluetooth outputs in rounds and the Space view — 2026-12-21

The Mac and iPhone engines now report which outputs are Bluetooth (CoreAudio
transport type; iOS route port type). A round's readiness and plan carry a
Bluetooth mask per Device beside the onboard one, and every result pair says
`bluetooth`. Devices before this change reject the new records, so update
every participating Device; the new code still accepts the old form. Windows
does not report Bluetooth yet, so its separate outputs show as "other".
AVOIN's Space view colours the line from a Device to each of its points:
green for onboard outputs and microphones, blue for Bluetooth, orange for
other separate outputs (HDMI, wired, USB). Unit tests, web tests and macOS
and iOS compile checks pass; not yet seen on hardware.

## Playback timing from calibration rounds — 2026-12-20

Each Device now corrects its playback output from every Session round. The
round's arrivals give each pair of Devices that both play onboard and record
their distance with every latency cancelled; the rest gives each onboard
output's lateness and each microphone's delay, by medians. A separate
speaker is assumed only to be within 15 m: the distances place the
microphones, and its position and lateness are fitted together, which needs
4 microphones at least 0.3 m apart; with fewer its lateness is a range and
its middle is applied. The first hardware round had 3 microphone positions:
the ThinkPad (−10.9 ms) and XR (+10.9 ms) were corrected, the three
Bluetooth speakers not, and playback stayed out of sync. From that round the
middles are +225 ms (Mac CLI Device), +160 ms (12 mini) and +5 ms (Mac Web). A Device's offset is its channel-1
lateness against the median Device. It is applied as `output_correction`
after its own result and again as each member's readings arrive, and shown
in AVOIN's Space view ("Playback timing") with the correction applied.
The previous manual correction (−21 ms on the MacBook) is replaced by the
first round.

Unit tests with known positions, latencies and microphone delays recover
onboard offsets within 0.2 ms; a 30 ms wrong reading moves the other Devices
by under 2 ms. A Bluetooth speaker 200 ms late, 4 m from its Device, gives
a range covering its offset with 3 microphones and its offset within 1 ms
with 5. Web tests passed, 105 of 105. Compiled to a
scratch folder only: the CLI calibration test, extended to check offsets
and the applied correction, has not run, and nothing was tried on hardware.

## Timing on 5 GHz with five broadcasts — 2026-12-20

All Devices on air on 5 GHz. Router ping 5.5 ms; ThinkPad 10.2 ms, iPhone
12 mini 11.1 ms, iPhone XR 11.4 ms (40 pings each, no loss, worst 22 ms).
The Session's Response time was 695 ms. Mac Web's four incoming streams all
played at 695 ms delay with 4–5 ms arrival jitter, 9–32 ms worst gaps, no
missing or late frames and no capture overruns; two of the streams
recovered 16 and 22 packets after one primary change each. By ear the
speakers were 20–50 ms apart, so the spread comes from output latency, not
the network. Read with `nettop`, `ping` and `audio_streams`.

## Wi-Fi band and Bluetooth — 2026-12-20

Measured with `nettop`, `ping` and the Wi-Fi report during the physical
Session (no packet capture: `tcpdump` needs root, Wireshark is not
installed). The Mac was on 2.4 GHz channel 5 while streaming Bluetooth A2DP.
Router ping: 2540 ms average with 10% loss; ThinkPad 2503 ms; iPhone XR
2130 ms. With the Klipsch disconnected: 121 ms, bursts to 383 ms. On 5 GHz
(channel 100, 80 MHz) with the Klipsch connected: 4.5 ms, no loss.

Our traffic was light: about 3.4 Mbps in and 3.1 Mbps out on Wi-Fi in total.
One remote Device sent audio at about 1.2 Mbps to Mac Web, which relayed it
to the Mac app over the Mac's four local links. The Mac app and Mac Web sent
about 10 KB/s per link, the rate of a silent FLAC stream. UDP drops for full
socket buffers stayed at 0.

## Fast response time — 2026-12-20

The saved Session readings reached 5063 ms and stayed there while the
displayed average fell to 243 ms. The writer followed the highest fresh
listener mean. One bad batch could trigger an increase, while a decrease
needed two minutes of very low readings from at least two listeners.
The historical data cannot identify which listener triggered each rise.

Fast now filters each listener's latest three batches before gossip, ignores
cached reports older than selection and allows a decrease after ten seconds
of confirmed headroom. It keeps the existing margin and 20% headroom.
Update every participating Erlang runtime. An older listener can still send
unfiltered measurements.

Both regression cases failed before the change. All 31 response-time tests
passed afterwards. The CLI preset test passed. Five synthetic broadcasters
on one Mac switched from 150 ms to Fast during a 25-second observation.
All 25 paths settled at 60 ms. Each repositioned once during the reduction,
with no new missing frames, late packets or primary changes. Silent outputs
cannot establish audible quality or reproduce the original hardware timing.

## Route stability — 2026-12-20

The [standby decision](../src/Apps/cli/README.md#when-a-primary-goes-quiet)
is in `ba_stream_routing`. The engine reports primary progress and the
measured stall threshold. Erlang rechecks the affected connection, allows
a bounded wait for overlapping gaps, and records the outcome. A disconnect
still resumes a standby immediately. Rebuild the runtime and engine together.

On macOS, 19 focused EUnit checks and the native rejoin test passed.
With the default packet settings and a fixed 150 ms Response time, all
20 existing paths survived the fifth broadcast. All 25 then advanced for
four seconds without changes or playback gaps. Two 80 ms primary outages
on one listener started 0.7 ms apart. Both deferred and kept their routes.
In a separate five-second isolated outage the backup took over after
55.6 ms and recovered seven packets. Neither test recorded new missing
frames, late packets or playback jumps on the affected listener.

These were CLI Devices with synthetic input and silent outputs on one Mac.
The earlier apparent receiver restart did not recur. Its cause and results
on the mixed physical Session remain open.

## Five simultaneous broadcasts — 2026-12-20

Native recovery now schedules each predicted sequence only once, including
across wrap. A selected primary that never starts or stalls before jitter
training is reported after two seconds. Only a specific primary stall can
trigger standby promotion. Forwarding eligibility follows authenticated
arrivals, including late media, via a small native query. Explicit automatic
recalibration discards the previous measurement window. Diagnostics include
the selected connection, latest per-stream measurement and slowest recent
listener mean. Rebuild the native engine and Erlang runtime together.

On macOS, 44 focused EUnit checks and the native rejoin and engine control
checks passed. A five-second primary interruption recovered without a gap.
The separate automatic preset test passed. Five synthetic broadcasters
with silent outputs passed on all 25 paths at 350 ms with default packet
settings and at 150 ms with the packet wait experiment enabled.

**Before the route stability change.** At 150 ms with default settings, several receivers
reported stalls within milliseconds of one another. Across the four-second
sample there were 11 counted primary changes. Two paths missed 67 and 576
frames respectively. Another changed connection with zero counted changes,
suggesting a receiver restart. These runs do not establish that the wait
experiment caused the difference. Physical playback, the Mac Web to ThinkPad
stall and Fast rising to 5063 ms remain unverified on the changed code.

## Output kept open while the speaker is on — 2026-12-20

An iPhone XR with its microphone off and nobody on air dropped out of its
neighbours once its screen locked: the output was open only while a stream
played (or during a calibration round), so iOS suspended the app. Now, on every
platform, a Device whose speaker is on in a live Session keeps its output
running, silent between streams: the audio worker starts the engine and tells
the receiver, whose hold asks the engine to open the output (`hold_output` with
`keep`). An iPhone app stays awake behind a locked screen, and an attached
Bluetooth speaker does not sleep. Muting or leaving the Session closes it. A
calibration round then borrows the running output instead of opening its own.
A Device with both microphone and speaker off is still suspended in the
background. Costs: battery while idle, and Apple allows background audio only
for audible content, which App Review may question.

Verified: the engine compiles without warnings; the changed Erlang modules
compile (scratch build). `cli-output-keep-integration.py` is new and not yet
run; the Session calibration test must be re-run, since its members with the
speaker on now borrow a running output.

## Audio clock after sleep, round diagnostics — 2026-12-20

Mac Web refused two rounds as starting "in 141535 ms". The Mac had slept for
140 s with Mac Web's microphone off; its engine's Session time stayed 140 s
behind, because the engine stepped its clock only while capturing and otherwise
slewed at 500 ppm (days to recover). It now steps whenever it is more than
250 ms off. Before arming, a round compares the engine's Session time with the
Device's own and, if they disagree, says so ("audio clock is 140.0 s behind its
Session clock, as after the computer slept"), re-aligns, and asks for a new
round. A start outside 300–5000 ms also names the member whose clock read
furthest ahead. A speaker timing jump now reports its size, output group,
callback length and place in the sweeps, to explain the iPhone 12 mini's
failures. The AI's calibration results carry the round id, its age, who
recorded and who failed, and whether it started after the assistant's latest
request; the Chat header names the listening provider.

Verified: the changed Erlang modules compile (scratch build); the engine
compiles without warnings for Mac and iPhone; web app tests (103) including a
new one for the round status; Swift package builds and its tests pass.
`cli-clock-recovery-integration.py` now also shifts a listener that captures
nothing by 140 s and expects it to step; not yet run. Not checked: the real
iPhone timing jump.

## Each Device's own speaker reach — 2026-12-20

Each Device now reports how far its own speakers are from its microphone, at
most (`reach_mm`): the engine shell knows its hardware. An iPhone says 80 mm and
an iPad 150; a Mac goes by its built-in speakers' name, 200 for a MacBook, 350
for an iMac and 300 for other Macs; other shells say 150. The value travels in
the stack entry and the plan (`[Device, outputs, onboard, switch, reach]`) and
the round result lists it per Device. The Space view holds each Device's
microphone and onboard outputs within its own reach of their centre instead of
15 cm for all; a result without `reach_mm` keeps 15 cm.

Verified: web app tests (96), including one where a phone's outputs come out
more than three times tighter than the same points reported as 1 m apart; the
engine files compile without warnings; gossip unit tests (54) and the Session
calibration test pass. Not checked: the values against real hardware.

## Experimental Session Chat listener — 2026-12-20

Native `/ai` initializes OpenRouter Free and forwards new human Chat lines
from the current Session. Local replies and private prompts stay out of gossip.
Live and private contexts are separate. Existing local tools and Device
policies apply to requests from other participants. `/ai stop` drops queued
work and suppresses late replies. Twelve JS tests passed and the shared
Swift sources type-checked for Mac and iPhone. The new flow has not been
deployed or exercised with a live provider.

## In-app Session graph and calibration tools — 2026-12-20

ChatGPT, OpenRouter and Ollama can request three named tools through the
native Chat bridge. The local Device collects the Session graph, submits
`/calibrate` or returns the last Session round. Graph access follows Session
membership. Each participant checks calibration permissions. No new grants
or audio paths. A summary request cannot trigger another tool round.

Nine JS tests and six Swift tests passed. Shared Apple code type-checked for
iPhone. The four-Device simulated room check passed with a refusing neighbour,
overlapping rounds and restored audio state. The user previously confirmed
OpenRouter chat. Live model tool selection and app deployment remain untested.

## Windows synchronized system audio

ON AIR now routes the Windows playback defaults to separately installed
VB-CABLE, captures that virtual render endpoint and keeps local engine playback
on the saved physical output. Other local Devices read the same physical-output
mapping, avoiding recapture. A helper outside the app's process job restores
each role on stop or engine/app exit while retaining manual output changes.
Only one Device per Windows session owns the route. Cable endpoints are omitted
from acoustic calibration. See the product's Windows README for installation,
explicitly routed applications and forced-termination limitations.

The routing ownership/rollback unit test, native missing-driver IPC component
check and Windows build passed. The public CLI self-listen check played 71 synth
tones at 200.03 ms for a 200 ms target and verified mute/off-air cleanup. This
uses null playback and does not establish physical speaker synchronization.
The missing-driver CLI snapshot previously remained at `starting`: capture's
notification wrapper handled synchronous replies but missed asynchronous
`noreply` state changes. It now notifies the Session after asynchronous capture
failure and local speaker confirmation. The UI also gives an observed capture
error precedence over a pending STARTING label. Ten capture/control unit tests
and 34 UI state tests passed.

After installing VB-CABLE, Windows had selected its virtual endpoint as the
default output. The engine now uses the sole active physical output automatically
and normalizes virtual default roles before taking the temporary route, so OFF
AIR restores physical speakers. Both stereo and 16-channel cable endpoints are
excluded from physical selection. Multiple physical outputs still require an
explicit Windows default. Routing unit tests and the Windows build passed.
The manual `tests/Audio/Windows/system-audio-route.py` check passed through the public
CLI: ON AIR captured 86,880 frames using silent samples through the installed
cable, and OFF AIR closed capture. An OS defaults check confirmed all three
playback roles returned to Realtek Speakers and no test engine remained.
Physical playback and cross-Device acoustic synchronization remain manual checks.

## Private assistant in native AVOIN Chat — 2026-12-20

Windows ChatGPT now uses the shared `ba_chatgpt` client through `ba_assistant`
host bindings: loopback PKCE login, verified OpenID identity, account
registrations, automatic refresh, model selection, Responses events and logout
with revocation. Windows stores per-Device OAuth records with current-user DPAPI
and user-only file permissions; OpenRouter retains Credential Manager storage.
Apple's Swift ChatGPT client remains in place. Fifteen AI unit tests, the native
protected-storage test and an isolated packaged Windows host check passed.
Live browser sign-in and inference on a real ChatGPT account remain manual.

Windows sign-in rejected the original bare random `ext_agent_host_id`. New hosts
now receive a UUIDv4 URI (`urn:uuid:...`), matching OpenAI's supported host-ID
formats. Existing bare IDs are migrated before the next authorization and saved
before opening the browser; account registrations and credentials are retained.
Sixteen assistant/login unit tests passed, including migration, UUID format and
reuse after a failed browser attempt. The production module was compiled and
copied into the core and Windows app build; reopen the app before retrying login.

Native Mac and iPhone Chat handles `/ai` before the Device send path.
The Apple host handles ChatGPT plan sign-in, refresh and logout. Only an
explicit inspection requests Device state through the existing approval
path. The MCP adapter remains independent. The core still refuses to
gossip AI commands. Standalone Web has no login bridge.

OpenRouter browser login and same-device Ollama now share a Chat Completions
client. Switching providers clears history. Neither provider was tested live.

Six JavaScript and five macOS Swift tests passed, including a simulated
loopback redirect, context isolation and inspection filtering. The shared
Apple sources type-checked for iPhone and the Erlang chat module compiled.
No app deployment, live account, Keychain persistence, inference or physical
iPhone browser return was tested.

## Every Mac output in Session calibration — 2026-12-20

A Session round now plays every physical output device on a Mac: the
default output through the engine's output unit and each other device
(built-in, Bluetooth, USB, HDMI; not virtual, aggregate or AirPlay) through
its own HAL output unit, opened at `local_open` with `all_outputs` and timed
on its own clock. Each device is a group in `LocalMeasurement` with its own
rate, position and gap check; outputs are numbered default device first, up
to 8 per Device. An iPhone plays one route at a time: on a Bluetooth
speaker it lists that route and its built-in speaker, plays the Bluetooth
outputs, forces its own speaker (`overrideOutputAudioPort`) 1.5 s into one
silent slot (`local_switch`, sent by Erlang), plays the speaker outputs and
releases the override when the round ends. Each Device's stack entry carries
an onboard mask (a bit per output next to its microphone) and the output after
which its silent slot comes; the plan carries `[Device, outputs, mask,
switch]` and caps a round at 16 slots, silent ones included, and every
pair in the result says `onboard`. The local `--calibrate` is unchanged.

The Space view uses onboard outputs only for two-way distances and keeps a
Device's onboard outputs and microphone together; a separate speaker gets
its own output offset (one per Device's separate speakers) and is placed only
from the arrivals. A Device with no onboard output (an iPhone on a
Bluetooth speaker) is placed from what its microphone heard. With exact
arrivals in a simulated five-Device room, every point lands within 20 cm;
separate speakers are reported as uncertain to about 1 m, because their
latency is unknown and only differences between microphones place them.

Verified: the Space layout tests (12) and all web app tests (86); the macOS
engine builds into a scratch folder without warnings; the iOS engine shell
compiles against the iOS SDK; the plan gives the expected stack and slots,
with the silent slot and the 16-slot cap; the gossip unit tests pass (54). A
read-only probe on the owner's Mac lists Klipsch R-15PM (Bluetooth, default)
and MacBook Air Speakers (built-in) as the round's outputs. Not checked: the
Session calibration test, and a physical round, in particular whether an
iPhone's microphone keeps recording without a gap across the switch to its
speaker. Windows still counts itself out.

First physical round (3E9FB695): the Mac played its Klipsch pair and built-in
speakers and the iPhone 12 mini its ceiling speaker, then its own speaker, so
the switch plays. Three problems, now fixed:
- A peak in a slot's first 20 ms had no noise window before it, so its dB above
  noise came out as 136–151 and two silent slots counted as detected.
  `acoustic::response` now gives 0 dB without 10 ms of noise to compare.
- Results also drop every slot of a member whose failure record arrived: its
  slots are silence (`failed` lists them; their pairs say `failed`).
- The arm check's one message for three causes now names the cause with its
  numbers. The Mac app refused for one of them; the next round will say which.
- The 12 mini's recording failed as interrupted. A switching shell's microphone
  may now stop from 1 s into the silent slot until 0.3 s before the next sweep;
  the break is recorded as silence. "Interrupted" now says which check failed.
Verified: the shared and platform engine files compile without warnings, a
scratch check shows 0 dB for a peak at the window edge and unchanged readings
otherwise, gossip unit tests (54) and the Session calibration test pass. Not
checked: the microphone break on a real iPhone.

## Bluetooth speakers in Session rounds — 2026-12-20

An iPhone on a Bluetooth speaker pair arrived about 568 ms after its predicted
time (iOS under-reports the speaker's latency by about 585 ms), so both outputs
were heard at 38–40 dB above the noise but marked not detected by the 200 ms
limit. Session rounds now count arrivals within 1.2 s. Each slot's analysis
window runs 1.2 s past its sweep instead of 0.3 s, and only its first 1.5 s
is searched for the direct sound, so the next slot's sweep (3.5 s later)
cannot be taken for it. Devices record 1.5 s after the last sweep. Shared
arrivals may now be up to 1.2 s. The local `--calibrate` keeps its 200 ms.
Every Device needs the new build: an older one rejects arrivals over 200 ms.
Not checked: a physical round with the Bluetooth speakers.

## iPhone output to Bluetooth while recording — 2026-12-20

With its microphone on, the iPhone's audio session is play-and-record, which
kept the built-in speaker even with a Bluetooth speaker connected. It now
also allows Bluetooth A2DP: output goes to the speaker in stereo and the
iPhone's own microphone stays in use. iOS follows the speaker connecting and
disconnecting; the shell already reads the new output latency on each route
change. Verified: the iPhone app builds. Not checked: a physical iPhone with
a Bluetooth speaker, and how accurately iOS reports its latency.

## Space view: positions from two-way arrivals — 2026-12-20

AVOIN's Space view now places what a Session round measured, in
`space-layout.mjs`. Two-way distances between Devices cancel every Device's
output and input offset; multidimensional scaling places each connected
group, this Device at the centre and the lowest other ID straight ahead.
Then every mono output and microphone is its own point, fitted from all
arrivals with per-Device offsets by damped least squares, each held near its
own Device's other points where the arrivals cannot decide. A point's
uncertainty is reported relative to its Device ("Measured ± 4 cm on its
Device" or "Approximate ± 12 cm, held near its Device"). Devices are faded
markers; selecting one selects its points and shows their uncertainty halos.
The listener point is gone.
Verified: `tests/space-layout.test.mjs` (four Devices placed exactly in 3D with
random offsets; six phone-like Devices' outputs and microphones within 5 cm;
three stay approximate; a member that never reported, islands, Mac and Mac Web
in one place) and all 85 web tests; the view drawn in the browser from
simulated rounds. Not checked: physical Devices, phone layout.

## Members' arrivals for the two-way fit — 2026-12-20

A member's "finished" record now also carries its detected arrivals as
[slot, microseconds, dB above noise], at most 16. Every Device keeps them for
its last four rounds, in memory, and `calibration_results` lists them under
`peers`, mapped to output Device and channel through its own round's slots.
`beamaudio --calibrate --all` waits up to 20 s for every member's arrivals.
Verified: `cli-session-calibration-integration.py` (the starter holds the other
member's arrivals for all four outputs at the simulated 53 ms) and
`ba_gossip_tests`. Not checked: physical Devices. Devices on the previous
build reject the new record, and with it the "finished" Chat line.

## Neighbour calibration — 2026-12-19

`/calibrate` no longer has a leader. The typing Device names its group, itself
and up to seven connected neighbours. Each member promises one stack entry: its
Session time when ready and its output count, or 0 outputs when calibration is
off, it is busy in another round or it observes. The records go one hop, to
neighbours only. Whoever holds the complete stack derives the plan and tells
its neighbours, and every Device repeats it as it arms. The plan follows from
the stack alone: start 3 s after the last entry, slots in entry order. A
silent member fails the round after 20 s.

[cli-session-calibration-integration.py](../tests/Swarm/control/README.md) runs four
CLI Devices with a neighbour target of 1 in a simulated room
(`room_engine.cpp`, the engine core with a fake sound card, 50 ms of air).
On the chain d1–d0–d2–d3, d0's round calibrated d0 and d2, with all 4 paths
at 53 ms; d1 refused. Then d0's round and d3's round overlapped: d2 joined
d0's and counted itself out of d3's, and both completed. The test builds the
engine core from source, because the prebuilt engine predates scheduled
sweeps. No physical round, app build or old-version Devices tested. A Device
running the previous version never answers, so its neighbours' rounds time out.

## Session calibration — 2026-12-19

Chat `/calibrate` now sends a signed, short-lived gossip invitation. The
initiator collects ready output counts for five seconds and publishes one
Session schedule for up to eight Devices. Every participant records locally
from before the first sweep through the last. Four-second sweeps start
3.5 seconds apart, one per mono output. The engine mutes normal playback
and feeds silence to existing senders. A native worker analyzes each path
using the offline analyzer's impulse response code. Each Device saves a
separate summary and gossips detection and clipping counts. Temporary
recordings are removed on worker exit. The CLI local test remains separate.

Compiled Erlang, passed the dependency check and syntax-checked the iOS
shell. Two temporary CLI Devices on a local Reception with simulated audio
shared one round. Both microphones were running before calibration and both
microphones and speakers were running afterward. Both listeners detected
all four paths at 52.97–53.02 ms for a simulated 53 ms delay. A separate
native check verified cancellation leaves a borrowed output open. The
initial simulator inherited the saved Session settings and was stopped
before sending any calibration command. Subsequent runs used empty defaults.

No physical Session round or app deployment yet. Device clocks and hardware
offsets still affect arrivals. The viewer does not combine these summaries.
The Mac and Web identities can represent the same physical transducers.

## Web UI and Monitor — 2026-12-19

The local CLI Device can start the optional OTP web application on demand.
The Mac launcher leaves the Device running when Monitor closes. Older running
Devices without the service need one restart to load this change.

Compiled the core and checked both fresh and running Devices with temporary
CLI profiles. HTTP returned 200, repeat opens reused the URL, the running PID
was unchanged and Monitor rendered one frame. Browser launch and continuous
audio were not tested.

## Latest calibration in BEAM Space — 2026-12-19

CLI and Chat share one local JSON snapshot. The viewer reads it on launch,
shows speaker and microphone measurements and labels assumed geometry.
Compiled Erlang and checked automatic saving through a simulated CLI Device
in an isolated home. The saved pairs matched CLI output. Verified both
imported 48 kHz paths and 29 bands each in the bundled page. No browser
visual review, new physical measurement or app rebuild.

## Session frequency response and `--calibrate --all` — 2026-12-20

Session rounds now report each path's 1/3-octave bands and strongest
reflection, computed in the engine with the analysis program's code (moved to
`src/Audio/native/analysis/response.h`). The Space view shows them for every Device,
with each path's slot, onset and the recording's length, rates and stride;
tags drop the ID part. Scroll, touch and trackpad pinch zoom toward the
pointer. `beamaudio --calibrate --all` starts a round and prints the
starter's result. Checked: the neighbour calibration test (bands on every
path, the command's printout, a member with mic and speaker off), web unit
tests, and the analysis program builds. Not checked: physical Devices, iPhone
engine build, pinch in the Mac app.

## BEAM Space in AVOIN — 2026-12-19

The layout study moved into the AVOIN web app as a full-window Space
view, opened by the ◈ button beside the graph button. It reads the Device's
`calibration_results`: the latest Session round, held in memory only, and
the CLI's saved local measurement. Session rounds no longer write files.
Calibrate sends `/calibrate`; a finished or failed round in Chat reloads
the view. Three.js 0.177.0 is copied in with its license. `beamspace --ui`
now starts the web service like `beamaudio --ui` and opens the view.
The experiment's simulation sliders and its folder were removed.
Checked: layout unit tests, the neighbour calibration test reading results
through the CLI with no Session file written, and the view in a browser with
the local measurement. Not checked: a Session round drawn in a browser,
GLB export, phones and dark/light themes.

## BEAM Space layout study — 2026-12-19

`beamspace --ui` opened a local Three.js
viewer with synthetic positions, height edits and glTF 2.0 binary export.
Checked the bundle and layout geometry for 1–24 channels. No visual review,
GLB round trip, live Session connection or acoustic fit.

## Local calibration from Chat — 2026-12-19

The local Device API decodes `/calibrate` and `/calbirate` to the atom
`calibrate`. Other text keeps its original bytes. Incoming chat history
never executes commands. The existing calibration worker reports progress,
failures, clipping and per-channel timing and signal quality through local
info notices. The CLI continues to collect the full result by job ID.
The Mac packaging script now includes the synth and analysis executables.

Static Erlang lint and syntax checks for the changed UI module, build script
and plists only. Added a command decoding test. The app build, EUnit,
audible CLI measurement and Chat test remain to be run.

## Local acoustic calibration — 2026-12-19

[CLI usage](../src/Apps/cli/README.md#local-acoustic-calibration-on-macos).
One idle Device can measure its own outputs and inputs. A temporary OTP
worker checks calibration consent, opens the Device's engine, asks the native
synth for a mono sweep, records each input through both output slots and
runs native analysis on each channel pair. Only one output plays at a time.
The host clock and sample positions provide timing. No stream publication,
Response time subtraction or saved output correction enters this measurement.

Compiled the Erlang runtime, macOS engine, synth and analysis. Two checks used
the public CLI with a temporary simulated hardware adapter linked to the
native engine. Both injected a 3 ms delay and distinct gains on each path.

| Output × input | Rate | Observed delay | Measured gain at 1 kHz, output first |
|---|---|---|---|
| 2 × 2 | 48 kHz | 3.00 ms on all four paths | 1→1 −0.1, 1→2 −12.1, 2→1 −6.1, 2→2 −18.1 dB |
| 2 × 1 | 44.1 kHz | 3.00 ms on both paths | 1→1 −0.1, 2→1 −6.1 dB |

The stereo check used `calibrate_local` and `analysis_result` directly through
`call device`. The mono-input check used the new `--calibrate` command.
Real simultaneous Core Audio I/O, OS permission prompts, physical routing
and acoustic repeatability remain unverified. No multi-Device round, ranging,
3D fit, UI or deployment in this step.

## Roadmap review — 2026-12-16

Relay loop prevention comes first. Restored acoustic calibration, distributed
DSP, synchronized Mac source playback and OS audio integration from the
[November decisions](old-stuff/2026-12-07/PLAN.md) to the [active plan](PLAN.md).
These are design goals. No runtime changes or new measurements in this review.
Regression results stay here and in the test guides.

## Test scope — 2026-12-16

All available default suites passed on macOS (`20261216-001501`).
Of 50 selected, 47 passed, zero failed and three required Windows
(Reception release smoke, shared web integration and web Session rejoin).
EUnit and default audio backup both passed after the
[December 15 fixes](#graph-and-failover-tests--2026-12-15). Stream sweep,
automatic calibration and offline Azure status tests also passed.

The default run excludes the 16-, 100- and 1,000-Device load regressions.
The [December 14 full run](#initial-neighbourhood-selection--2026-12-14)
remains the reference for the 100-Device failure.

Documentation review confirmed that the load test checks Watch coverage after
join and checks playback over active paths. Neither it nor the four-Device
failover test establishes independent backup coverage for every listener.
This review used the saved runner summary. No additional builds or tests.

## Graph positions — 2026-12-16

Local and Global each reuse their layout until the set of displayed Device IDs
changes. Starting, rerouting or stopping streams updates the connections in
place. All 11 layout tests passed. No UI build or visual check.

## Graph toolbar — 2026-12-16

AVOIN uses a Local/Global switch, a green Live toggle and icons for Fit,
Connections and Legend. Removed manual refresh and zoom buttons. Gesture
and keyboard zoom remain. All 28 graph tests passed. No visual review.

## Graph and failover tests — 2026-12-15

Updated four collection fixtures to use the internal monitor_graph atom.
All 22 connection map tests passed. In audio-backup-m6kc92cn both other
listeners depended on listener 1, leaving it without a safe standby.
The default test now selects a backed listener once and logs coverage.
Replaying selection on those snapshots chose listener 2. In the local
rerun audio-backup-lg14m66a all three had backups and listener 1 passed
all interruption and promotion checks. Routing is unchanged. The full
suite and the separate coverage regression were not rerun.

## Gossip messages and reads — 2026-12-15

The Session sends gossip only the five fields it uses. ETS reads omit
signed packets and routes, reuse one topic definition per query and
respect signed deadlines. Shared values use the same winner as newest.
Promise lapse checks use one pass and preserve the previous tie rule.
Added specs for record validation, publication, messaging and reads.

Compilation with warnings as errors, 59 gossip and privilege tests and
the 14-module Dialyzer check passed. Unknown external calls were excluded.
No live Session or performance measurements.

## Gossip coding conventions — 2026-12-15

Typed outbound frame kinds now become binary names at encoding. Local and
received records share a constructor. Signing and verification each match
the topic definition once. Repair uses the existing fingerprint index and
checks eligibility at lookup time. Newest selection uses the maximum tuple
with the same revision and author ordering. No wire changes.

Both modules compiled with warnings as errors. All 52 gossip tests passed
and the focused 14-module Dialyzer check passed with unknown external calls
excluded. No large Session measurements or live interoperability check.

## Offline Azure status tests — 2026-12-15

Updated the mock arguments for `add_limit` and blocked subprocess launches
and URL opens in the status tests. Direct execution now includes the verb
tests. All 11 passed locally without Azure access.

## Receiver cleanup — 2026-12-15

Removed five unreachable branches. Playback sends an asynchronous cast
and cannot receive an immediate engine error. Disconnecting all streams
always selected every entry, so it now closes them directly in the same
order by group. The receiver compiled with warnings as errors, all 18
receiver tests passed and the 14-module Dialyzer check passed with unknown
external calls excluded. No live playback or suspend/resume check.

## Playback and stream control types — 2026-12-15

Playback directions and results, Response time modes and feed statuses
use typed atoms internally. The API, gossip and engine retain their wire
values. Compiled with warnings as errors and passed 57 focused EUnit tests.
Dialyzer checked 14 modules with unknown external calls excluded. The five
unreachable branches in ba_audio_receiver (777, 782, 941, 943, 944) also
appeared on the unchanged 716ede7 sources. No live playback check.

## Communication types and configuration keys — 2026-12-15

Neighbour decisions, collection kinds and gossip repair operations use
atoms internally. Privilege checks and ratings have type declarations.
Wire and saved privilege values remain unchanged. Configuration commands
reuse existing atoms or store binary keys. Rating keys use literal matches.

Changed modules compiled with warnings as errors. 99 focused tests passed
initially. After correcting the new test's file path type, all three CLI
statistics tests passed, covering the remaining failure. No Dialyzer or
live Session run.

## Typed gossip records — 2026-12-15

Added typed record kinds and policy definitions. Deadline and forwarding
priority use the parsed kind. Wire identifiers are unchanged. Compiled
the changed modules with warnings as errors and passed 52 gossip EUnit
tests. Dialyzer and live interoperability were not run.

## Communication draft — 2026-12-15

Mapped the signed topics and revision rules in [Communication](COMMUNICATION.md).
Source review only. The proposed interface has no runtime or wire changes.

## Audio relay graph — 2026-12-14

Active audio uses hop levels and selectable upstream paths. Idle graphs
retain the mesh layout. All 27 graph tests passed, including a synthetic
60-Device layout. Live visual verification remains open.

## Azure lab commands — 2026-12-14

Combined the regional scripts into `test-azure up` and `test-azure kill`.
Eight additional regions passed Azure template validation for Standard_B2ats_v2.
Checked command dispatch and regional limits with mocks. No live scaling or
teardown was performed.

## Membership and ban checks — 2026-12-14

The CLI ban test now waits for both ends of the direct path before banning
and verifies that a peer reconnects after Unban. The two-Reception test
still checks local Forget without immediately banning the disconnected peer.
Both focused checks passed once. Full-suite timing remains unverified.

## Playback control visibility — 2026-12-14

Device snapshots expose the active local system-audio incarnation in
`local_playback` on supported platforms. The UI shows track controls left
of the microphone while broadcasting. Local steps check the current
incarnation and use the local Music engine. Remote steps still require
a live offer and follow the existing approval path. 33 UI state checks
and 26 Device state and receiver checks passed. Live Music control and
touch layout remain unverified.

## Azure lab region discovery — 2026-12-14

Removed unconditional region recommendations from bazure help. The
region listing now queries the selected subscription and configured SKU.
The CLI hides routine subprocess logs, summarizes capacity failures and
combines empty diagnostics. Read-only Sweden Central status printed one
empty result. Eleven CLI tests passed. The trial listed Standard_B2ats_v2 in Sweden Central.
No VM was provisioned. The previous subscription was unavailable to verify
shared regions, and the trial returned no quota rows.

## Large test, 360 Azure Devices — 2026-12-14

Lab: 14 regions of 25 Devices plus 10 in northeurope (15 on each region's first VM, 10 on its
second), the Mac app, Mac Web, an iPhone XR and an iPhone 12 mini: 364 known. All readings come
from `beamaudio monitor --output graph`; nothing here is a measurement of the VMs or phones.

**Found**
- Graphs received: 160 of 362 in a 120 s window (15:51), 158 of 359 in 60 s (15:57), 189 (16:00),
  257 of 364 in 20 s (16:07). Coverage rose with the Session's age, not with the window, so the
  windows are not comparable. At 153 Devices earlier: 31, 60, 68, 86, 96 graphs at 5, 10, 20, 40, 80 s.
- Gossip per Device: median 82 messages/s (32 KiB/s), maximum 219, no higher than at 153 Devices.
  Send errors up to 2.8% on the worst Device.
- Playback: 0 late packets, retries 0.4-0.6% of packets, about one jump per listener. One
  listener (southeastasia-19) had 2.68M missing frames (56 s) and 24% retries; the next worst had
  under 73k. Both iPhones had 0 missing frames throughout, including while the Session came down
  from 364 to about 20 Devices in 16 minutes.
- Stream paths reached 14 nodes (neighbour paths 2-8). Response time grew to 7,956 ms.
- Two on-air Devices on one Mac gave the XR a flanger (open point 5 in DESIGN.md).
- Only 2 of 160 reports carried `heard_on_air`: the Azure Devices ran a release without it, so the
  on-air agreement check was not exercised at scale.
- The 12 mini overheated while charging after 2.5 h of playing. No phone readings exist.

**Instrument before the next test**
1. Collector: per Device, the arrival time after the request, blocks received of expected, and
   report size; count of incomplete reports. Separates slow gossip from lost blocks from size.
2. Per stream: mean delay, hop count, clock offset and probe round trip. Per Session: the
   listener that sets the Response time target.
3. Loss over time: time of the last loss, number of episodes, longest gap, size and cause of each
   jump. The counters are cumulative and cannot say when 56 s went missing.
4. Gossip by kind: built. Each Device counts, per topic family, published, forwarded, greeting, received, duplicate and stale records (count and bytes) and its repair messages (digest, offer, want, river), always on. The counts travel in the report as `gossip_kinds`; the Monitor sums them in `stats.gossip_kinds` and prints the five families with the most bytes. For per-message detail on one machine, `beamaudio measure --start --sources network` still records every row.
5. Phones: thermal state, battery, CPU and memory in the report.
6. Lab: per-VM CPU, recorded by the tests, not `bazure` (15 Devices share 2 vCPUs, never read).
7. A short ring of timestamped stream and path events per Device.
8. How long the collector keeps a Device after it leaves.

**Gossip flooding, 2026-12-14.** Every Device received each river record about as many times as it has
neighbours (3.3 duplicates per first copy on a 12-Device Session; about 8 predicted at 360). Built an
eager/lazy tree per author (`ba_gossip_tree`, DESIGN.md §gossip). On the same 12-Device Session
(`session-load.py --devices 12 --change-publisher --loopback-ice`, three or four runs each, counted by the new
gossip kinds): duplicates per first copy 0.9–1.1 against 3.1–3.3, gossip bytes 1.7–2.0 MB against
3.3–7.6 MB. Not yet seen at 360 Devices; the run-to-run spread is wide because the mesh differs each time.
Mixed versions: an older Device rejects `announce` and `prune`, so the whole Session must run one release.

**Self-rating, 2026-12-14.** `ba_rating` (low priority, every 3 s) publishes two enums: `delay` (quick, average, slow;
absent for a Device that is not listening) and `availability` (free, working, busy). Delay: own listening delay against
the mean of the others' reported delays (quick up to 1.5× + 100 ms, average up to 3× + 300 ms) and slow above the Response
time. Availability: the worst lateness of its own timer in the last five ticks and its gossip queue (free under 100 ms and
100 messages, working under 500 ms and 1000). The thresholds are first guesses to be corrected from a large test. On the
wire a rating is the position of its word (`{availability: 0, delay: 1}`); only the screen and the Monitor turn it back into
words. It travels in the graph report, and each Device tells its direct neighbours with a neighbours-only `rating` promise,
sent when it changes. A neighbour's Device row shows "Free, average - Direct" in place of "Connected - Direct", and falls back
to "Connected" until a rating arrives. The Monitor shows `Ratings  Delay slow n/N | Availability busy n/N`. Not built: busy or
slow Devices staying out of Automatic Response time, and asking them to identify themselves.

**Delay summaries, 2026-12-14.** The Automatic writer gossips a `watch_delay` record (lease 60 s, renewed every 20 s). A listener answers
it with one `fold` frame (`ba_fold`) to the neighbour the Watch first came through, and each Device merges what it hears from below, so the writer
reads the listeners' slowest delay, count and age from a few small frames. Devices without a Watch parent still flood `response`, and the writer reads both.
The writer publishes `delays` (listeners, mean, slowest, at most every 10 s); `ba_rating` compares a Device's own delay with that mean (it used the Session
mean as its own delay before, so it always rated quick). 12 local Devices: `response` went from 30% of gossip bytes to none, with about 110 `fold` frames instead. A first run
appeared to save more than it did, because the receiver rejected every `fold` frame (its length was not a multiple of 16) and the sender still counted it; the
Automatic calibration integration test caught it. Not run on Azure; the Monitor's Device
rows show the delay only for Devices that flooded it themselves.

**Greeting by digest, 2026-12-14.** A new path sends only a `digest`; equal digests end it. A differing one is answered with up to
four pages of 64 fingerprints (`offer`), the other side sends `want` frames of 8 for everything it lacks and compares again 1 s
later. A neighbour that sends no digest within 2 s gets the full greeting as before. No wire change. 12 local Devices:
0.06 MB of greetings in 0.55 MB sent (was 1.4 to 1.9 MB in total). DESIGN.md open point 12 has the rest.

**Automatic keeps the Response time while it calibrates, 2026-12-14.** Choosing Automatic, Fast or Safe no longer writes 1500 ms first. It
writes a new revision at the Response time in force and calibrates from there, so the speakers move once, to the calibrated value.
Devices tell a selection from other records by a new revision at an unchanged Response time (the old marker was the value
1500). This supersedes the 1500 ms start of 2026-12-12 above. A start below what the listeners need is raised by the existing
emergency rule, so a low Manual value can still show a raise during calibration. The web preview does the same.

**Graph Watch (`swarm_watch`), 2026-12-15.** A Monitor asks once with a signed `watch_graph:<id>`
record (interval 5 to 60 s, lease up to a minute) and every Device reports to it each interval at its
own offset, instead of the Monitor flooding a `collect_request` per poll. The asker keeps the newest
report per Device in a table anybody reads; `session_graph_watch` renews and reads in one call, and
`beamaudio monitor --output graph --watch` uses it. `reply_via` is now a topic flag. In a local
12-Device Session all 13 reported within 5 s. Not on Azure yet; the UI and the delays are still on
the old paths. See DESIGN.md open point 4.

**Delay Watch moved onto `swarm_watch`, 2026-12-15.** The lease, the parent, the grant check, the parts from below, the
once-a-second send-up and the writer's renewal left `ba_response_time` for `swarm_watch`; the Response time reports its
batch, is told a summary and decides. `ba_fold` gained `slack/1`, `fresh/2` and `window/0`. No wire change.
See DESIGN.md open point 11.

**Web UI on the graph Watch, 2026-12-15.** The connection graph dialog reads `session_graph_watch` (a local call that also
renews the Watch) at 300 ms while Devices keep reporting for the first time and every 2 s after, instead of a
blocking collection plus polling.

**To design**
- The graph subscription (DESIGN.md open point 4): one-shot collection of 360 reports does not
  finish in 120 s.
- A bound on relay depth. A 14-node chain is the likeliest reason the Response time reached 8 s.
- Whether one far listener should set the Response time for everyone.
- Whether two on-air Devices on one machine are allowed.

## Safe departures diagnostic — 2026-12-14

Repeat `audio-backup-5l085zrz` used an initial calibration floor of
3,000 ms and a 15 s decrease timer in the test fixture. Safe dropped
to 200 ms after 144.5 s from the start of departures. The continuity
assertion failed. Listener 9 added 438,528 missing frames and the other
eight added zero. The snapshots do not establish when the loss occurred.

The opt-in CLI test `audio-backup-integration.py --safe-decrease`
(`audio-backup-z8b3imgt`) calibrated 30 Devices at 240 ms. After 20
departures and the full 180 s wait the budget remained 240 ms. The
decrease assertion failed. The 200 ms Safe floor precludes a target
below 168 ms even with the two-second timer override. All nine remaining
listeners advanced by over 46,000 packets each on their original SSRCs
with zero new missing frames. All 24 focused response tests passed.
The diagnostic now identifies the floor condition in its failure message.

## Stable startup calibration — 2026-12-14

The writer now tracks the peak target and waits for three stable seconds
within a 5–20 s initial window. A 25 ms cumulative peak increase extends
the wait. At 90% measured budget use it raises immediately. The selected
target includes 20% headroom. See DESIGN for the steady-state rules.

Two short local CLI runs used 100 Devices plus Monitor, four-neighbour
target, tone and null output. Fixed 1,500 ms (`fixedstartup-1t8f68gv`)
saw a maximum batch mean of 75.8 ms and zero reported missing frames.
Safe (`safe100-l39iuhmw/safe-delay-reports.json`) delivered all 1,088
reports. The highest batch mean of 463.5 ms gave a target of 1,183 ms.
All 100 Devices observed the single change to 1,420 ms at the writer's
10.81 s mark. All four snapshots showed 99 listeners with tone, no late
packets and no missing frames. No missing-frame incidents were recorded
through 54.96 s. Topology and load differed. This does not isolate a cause
or verify physical playback, longer-term decreases or the full regression.
Temporary hooks removed. Compilation and 24 response-time tests passed.

## Adaptive reporting and sustained decreases — 2026-12-14

Fixed mode suppresses delay gossip. Adaptive modes report overages and
excess after initial calibration. See DESIGN for the policy.
The 100-Device Safe CLI repeat (`safe100-4n1c6drk/safe-delay-reports.json`)
confirmed margin 200 on all Devices. All 1,312 reports reached the writer,
including 195 overages. The seven settings after startup were 461, 556,
736, 1,120, 1,405, 2,408 and 3,058 ms. No change after 12.51 s.

74 listeners recorded 2,909,797 missing frames across the run. The last
incident was at 15.92 s. Both final snapshots showed tone on all 99
listeners. Reopened streams account for differences between cumulative
incident deltas and surviving speaker counters. Run duration (54.7 s)
and load differed from the previous repeat. Temporary tracing removed,
obsolete threshold calculation removed, compiled and 21 focused tests
passed. Timer tests simulate expiry. A full two-minute live decrease
remains unverified.

## Safe revision fix — 2026-12-14

The session allocates the response setting revision once, advancing past
the previous setting even for same-millisecond writes. Gossip signs that
revision. The exact stale-write guard remains. Compilation and 64 focused
response and gossip tests passed after removing temporary tracing.

The repeat CLI run `safe100-d3t8ie8o` confirmed margin 200 on all 100
Devices. All 3,264 reports matched writer receipts, including 287 over
threshold. All 29 writer requests applied (23 increases, six decreases,
one decrease after the final snapshot). All recorded peer revisions matched
the writer. See `safe-delay-reports.json` in the run directory.

Playback remains unstable. Safe dropped from 1,500 to 200 ms, rose to
1,748 ms and repeatedly swung as high as 4,224 ms. The host reached 100%
CPU and reported memory pressure. All 99 listeners showed tone at 40.7 s.
At 74.4 s only 77 nodes reported and 16 showed tone. All 99 listeners
logged losses during the run. This diagnostic does not establish causality.

## Safe response time — 2026-12-14

In `safe100-dgf6w_cz`, the monitor selected Safe via the CLI before join.
All 100 Devices confirmed margin 200. All 1,019 outgoing batches matched
writer receipts by unique author, count and sum, including all 90 above
threshold from 73 listeners. See `safe-delay-reports.json` in the local
artifact directory. Temporary measurement hooks were removed after the run.

At 5.95 s the setting fell from 1,500 to 284 ms. The writer kept revision
1797238391605. All 100 peers received 1797238391606. The session caches
a local timestamp before gossip publishes its own revision. The writer
attempted 458, 678, 980, 949 and 200 ms using the earlier revision.
The exact revision guard in `apply_adjustment/3` excludes stale requests.
No further change applied. The earlier run lacks writer traces.

93 listeners reported missing frames across the run. About 99.94% of
reported missing frames were in batches timestamped within five seconds
of each listener's setting change. The final two graphs showed tone on all
99 listeners and unchanged total missing frames. Reopening a stream can
reset its counters. This was a short diagnostic, not a regression pass.

## Response time and frame loss — 2026-12-14

The 100-Device load test defaults to Automatic. The 200 ms interruption
test and the fixed 1,500 ms comparison below are separate. Earlier recordings
were truncated and did not tag requests for increases. A fresh CLI run
(`timing100-qqb3meut`, 54.55 s, target four) used temporary measurement hooks
on all 100 Devices, removed after the run. The counters exclude Monitor.

- One distinct setting revision, 1,500 to 451 ms, observed 6.11–7.57 s
  after the on-air command. No subsequent increase. Of 1,518 outgoing
  delay reports, 125 from 77 listeners met the sender's increase threshold.
  This counts sends before forwarding, without proof of writer receipt.
- Of 14,044,804 missing frames reported across 99 listeners, 80,471 were
  in batches timestamped within one second of the local setting change.
  Batches use the latest native incident time. Loss recurred at 21–26,
  31–34 and 39–43 s on 85 distinct listeners in total across these later
  periods. All 620 batches reported 451 ms. The host repeatedly reached
  100% CPU. The final graph contained only 40 speaker rows. This run cannot
  separate CPU contention from the effect of a smaller playback budget.

## Primary tracking and route repair — 2026-12-14

- The engine now advances arrival time on a new highest sequence from the
  selected primary even when recovery predicted that packet. Held repairs
  do not reset the primary stall timer. The native SRTP regression reproduced
  below now ends with zero residual gap and fewer than 20 requests.
- OTP reports the selected primary to the engine, advertises its provider
  chain on promotion and checks both input slots for circular paths.
  The four-Device CLI test at 200 ms recovered within 37.5, 37.7 and 35.2 ms
  for 50, 500 and 5,000 ms interruptions respectively. No new missing frames,
  late packets or playback jumps. Promotion within four seconds passed and
  the new primary stayed selected after restoration.
- In the first Automatic rerun (`playback100-fulbxol2`), all 80 listeners
  with tone progressed over the final 20 s without additional missing frames
  or late packets. They added 26 retries. Seventeen had recorded losses.
  All 19 silent listeners logged three engine setup timeouts apiece.
  A timeout now gives other confirmed providers preference, reusing the
  capacity refusal delay. Unlisted peers use the current monotonic time as
  their default deadline because that clock can be negative. All 28 focused
  receiver and feed tests passed.

The follow-up Automatic run (`playback100-o_up6c42`, same four-neighbour
target) ended with tone and one primary on all 99 listeners. All primary
chains reached the publisher. Of 97 listeners with held inputs, 36 had no
shared relay, 51 shared a relay and 10 had a standby chain through the
listener itself. Thirteen of the 36 with independent paths reported missing
frames. The graph at loss time may differ from the final snapshot.

The final rows reported 28 listeners with missing frames, 3,058 late packets
and 36,646 retry requests. Ten of 88 listeners present in both final samples
showed increased missing-frame counters. Some counters reset on reconnection.
Device 57 reported maximum media queue delay of 790 ms and a current budget
of 400 ms. These measurements do not establish the budget at the time of the
delay. Host load, startup and topology varied between runs. This was a short
CLI diagnostic, not a passing 100-Device regression. Calibration was unchanged.

## Playback under load — 2026-12-14

The original four-neighbour fixture (`session-load-6l2o2up3`) had 50 listeners
whose primary and standby providers had no common relay in the final graph.
32 recorded missing frames and 30 of those also recorded standby recoveries.
Of 39 with a shared relay but no apparent dependency on the listener, 33
recorded missing frames. Every listener had at least 177 seconds of continuous
playback. The final paths may differ from those in use at the time of loss.

Two diagnostic runs used the public CLI, local Reception and SNTP, 100 Devices
plus Monitor, target four, tone and null output. Eight listeners and the
publisher recorded measurements at 500 ms. The regression fixture leaves
the packet wait experiment disabled. Both runs started at 1500 ms. One
used Automatic, the other fixed the offset before joining. The graphs and
host load differed. This comparison does not isolate a single causal variable.

| Last graph, about 48 s after going on air | Automatic | Fixed 1500 ms |
| --- | ---: | ---: |
| Devices reporting, including publisher and Monitor | 101 | 101 |
| Listeners with tone above −90 dB | 86 | 99 |
| Listeners reporting missing frames | 58 | 0 |
| Late packets | 15,033 | 0 |
| Packet re-requests | 409,650 | 0 |
| Gossip envelopes sent since launch | 782,853 | 80,430 |
| Largest media queue delay among sampled listeners | 1,068 ms | 15 ms |

Automatic reached 100% CPU on 17 of 19 available host samples in the first
30 seconds, with memory pressure warnings. Fixed reached 100% on one of
30 samples. The Automatic graph at 37 s and the one at 48 s had the same
91 speaker rows and no additional missing frames or late packets. Six
receivers still added 18,937 re-requests. Eight listeners had no speaker row
and five had zero accepted packets. An empty buffer before the first decoded
block does not increment the missing-frame counter.

- **Calibration traffic.** During the first three seconds the nine recorders
  saw 2,535 response gossip events including duplicates on Automatic and
  none on fixed. Both saw publication confirmations. Automatic starts
  reporting on first playback. Setting revisions restart the 16 s collection
  window and clear the last report in `ba_response_time`. These records
  flood at control priority. The first 2,500 records per Device were read,
  so this breakdown covers startup only. The Automatic budget had changed to
  1042 ms by the individual stream reads. The comparison implicates CPU
  contention and calibration traffic, but does not isolate budget changes.
- **Deadlines.** Device 57 advertised two routes sharing only the origin.
  Its worker saw a 1,068 ms queue delay, 964 standby recoveries, 1,100
  recovery deadline expirations and 68,784 missing frames. Device 88
  dropped 308 queued items. Both inputs depend on the same local worker,
  and held providers only resend packets present in their history.
  Cumulative maxima do not identify the cause of each missed frame.
- **False stall reproduced.** In a network-free native component check at
  200 ms, one primary delivered all 1,050 authenticated packets in order at
  4 ms intervals with a single additional 60 ms delay after packet 50.
  After four more seconds, the reported gap was 4,060 ms, with 1,006
  requests counted and 1,000 packets classified as recovered. Zero and
  20 ms delay controls had neither symptom. The check exercises tracking,
  without a connected transport or audio rendering. In `Receiver::receive`
  a predicted packet increments the recovery counter, suppressing the
  arrival update even when the newest packet came from the primary.
  Predictions can then stay ahead indefinitely. Device 88 reported a
  24 s gap and later added 3,056 requests while accepting 3,007 packets
  with no new late or missing frames.
- **Route divergence.** At 37 and 48 s the Automatic graph showed reciprocal
  primary links 68–88 and 66–70. Following active links from 19 listeners
  led into those cycles, including all five with zero accepted packets.
  Device 88 still named 51 as its source while 51 held the link. Device
  41 saw 2,440 unmapped packets. Retransmission supplies RTP payloads,
  while sender clock reports follow the active route. The snapshots support
  investigating stale provider paths and missing clock mappings together.

Local artifacts under `builds/test-artifacts/` are `playback100-k6pcqd3k`,
`fixed100-9ahi13fj` and the diagnostic scripts and `arrival-check.cpp` in
`neighbourhood/`. All test Devices stopped. No production code, defaults
or regression limits changed during this investigation.

## Playback and backup coverage — 2026-12-14

Read the saved playing graph from `session-load-6l2o2up3`. All 99 listeners
had one open primary. Following each backup provider's open primary chain
towards the publisher gave these groups.

| Backup in the snapshot | Listeners | Above 1% re-requests | Missing frames |
| --- | ---: | ---: | ---: |
| None | 4 | 4 | 4 |
| Primary chain included the listener | 6 | 6 | 6 |
| Primary chain excluded the listener | 89 | 63 | 65 |

Reports span about 251 ms. Counters cover the run while routes describe
one collection. These observations cannot establish a persistent dependency
or attribute a lost frame to a particular route. No new load run.

## Scope decisions — 2026-12-14

The owner confirmed CLI consistency work is complete and attributed the
iPhone 12 mini incident to the expired signing certificate. Both items
are closed. Larger audio packets were declined. Receive batching remains
separate from packet size.

[Capture](../src/Audio/native/audio_engine/transport/sender.cpp) anchors samples to the
Session clock. [Playback](../src/Audio/native/audio_engine/playback/playback.cpp) still
uses the receiver's shared delay in both `remaining_ns` and the render
position calculation. The sender does not fix a final playback deadline.

## Neighbour and diagnostic cleanup — 2026-12-14

Removed the presence lookup on every neighbour refresh. A Device becomes
present through an accepted, connected path. The one-shot `here=false`
departure closes that path and is never retained or replayed. Older builds
sending `here=true` or `health:…` now get those records rejected by validation.
Current diagnostic chat still reports incidents. No join fallback, repair
traffic or audio thresholds changed.

All 61 focused EUnit tests passed across gossip, neighbours and audio traces.
The departure check covers direct delivery, no replay and rejection of
Session-wide forwarding. The full runner results below predate this cleanup.

## Initial neighbourhood selection — 2026-12-14

New Devices at target seven use three distinct random Reception contacts
when available. Each introduction has its own ID for the first second's
3+2+2 candidate allocation, including the contacts themselves. After that
any branch can supply missing candidates. Admission still uses a single
search ID. No periodic reshuffling, change to repairs or media routing.

Offline `neighbourhood.cpp --contacts`, 10,000 Devices, three seeds, all
ordered pairs. The model now caps degree at twice the target (previously
three times) and limits each initial search to eight contacts, retrying
isolated joins. This changes the baseline from the December 13 simulation.

| Initial contacts | Mean links | Mean hops | Worst hops |
| --- | ---: | ---: | ---: |
| 1 | 13.16 | 5.85 | 24 |
| 2 (4+3) | 13.11 | 5.77 | 24 |
| 3 (3+2+2) | 13.03 | 5.56 | 23 |
| Independent random | 10.29 | 4.32 | 9 |

All 12 graphs remained connected after removal of one maximum-degree
vertex. Maximum degree was 14 throughout. Independent random selection
made fewer links on average because it could not fill vacancies through
introductions. The three-contact model cut mean shortest-path hops by
4.9% compared with one. These are topology estimates, not measurements
of media delay, source upload or actual relay selection.

The CLI two-broadcaster check (16 Devices plus Monitor, loopback) passed
at targets four and seven. Across 28 listener streams per target, the
measurement window recorded zero late packets, missing frames, jumps or
primary changes. Mean intermediate relays were 1.14 and 0.57 respectively,
maxima 4 and 2. At seven, actual degree ranged from 7 to 12. This compares
targets and does not isolate the effect of the new join policy.

Full runner on macOS, 20261214-004026, 48 passed, one failed and four
unavailable. The 385 core EUnit tests, neighbour integration and 16-Device
load regression passed. The 100-Device regression reached all 99 listeners
with the four-neighbour fixture, which bypasses the new join policy.
73 exceeded the 1% packet re-request limit (median 2.51% across all 99)
and 75 recorded missing frames. CPU reached 100% and memory pressure rose
during playback. Cause unconfirmed. Three suites require Windows and the
1,000-Device regression requires 68 GB (24 GB available on this host).
No thresholds changed. Full validation remains incomplete.

## iPhone resume and quiet audio diagnostics — 2026-12-14

The mini's runtime recorded a 303,883 ms scheduling delay at 00:13:23
Helsinki time, a closed native engine control socket and two media sessions
ending with audio_engine_down. From 00:13:30 to 00:13:46 the control
connection was refused 32 times. The Swift host sets the engine port
at startup and the Erlang owner retries that port. The cause of the
pause and loss of the listener is unconfirmed. Both local seven-day
development profiles expired around 23:56 on December 13, after the last
successful Xcode run on the mini. No signing or deployment changes.

Debug audio summaries now require a problem. Routine clock slews, successful
transitions and recovery confirmations alone stay local. A new component
error, an increased feed drop count, an incident or trace overflow can
trigger a report. Failure details precede feed statistics. At this stage the receiver still accepted and ignored
legacy neighbour health messages. All 53 focused audio trace and gossip tests
passed. In a three-Device debug-on loopback check, the 20-second quiet
window produced six repair digests and no audio reports.

## Searches try fresh contacts before failed ones — 2026-12-13

After about 220 Devices left at once, the Mac (4 Devices left, target 7) kept searching for the
whole time: about 136 failed attempts to 59 departed Devices in 6 minutes, each with 4 ICE
requests and no answer, and no new neighbour. Reception can still name Devices that have left.
`ba_neighbours` now remembers the contacts of a finished search that never became a neighbour or
candidate (`failed`, at most 256, for 10 minutes), and the next searches try those last
(`queue_order/3`), so a live contact named by Reception is not kept waiting behind dead ones. All
contacts are still tried within the search, so nothing is starved; Reception connecting again
clears the memory. Not verified on a live Session: the cause of the XR's failure to rejoin was
not found (its log could not be read while it was out of the Session), so this may not fix it.
Unit tests cover the order and the memory.

## Deferred follow-up — mass departures — 2026-12-14

When most of a large Session leaves at once, the Devices
that stay can lose every provider and every neighbour together. 2026-12-13: about 95 of 100
Devices (the Azure lab) were shut down and the iPhone XR was without a source for 20–40 s.
Its log showed six bursts of 8 neighbour attempts, one a second, every one to a dead Device,
growing apart from about 24 s to 60 s, and the same dead Devices tried again. Failures arrived
one at a time over two minutes (ICE consent, 4–6 s each). Reception already skips disconnected
owners (see 2026-12-12 above), yet dead Devices were still being introduced for over four
minutes; whether abrupt power-off is not covered is not checked.

Trying fresh contacts first is implemented but awaits live verification. Other ideas for later include
a Session-wide `leaving` farewell (the Device's ID only) so survivors know the dead set by
elimination from the roster; leave only after the downstream listeners have reattached
(make before break, also on SIGTERM); neighbours spread over join batches and networks;
a last-resort direct attempt to the publisher, jittered and bounded by `capacity`, only when
every provider and neighbour is gone. Non-interference principle: a Device leaving must never
force the ones who stay to find something new at that moment.

## TURN only after a direct try fails — 2026-12-13

Every ICE agent (neighbour paths, setup attempts, audio paths) allocated a TURN relay port as
soon as it gathered, against a relay range of 41 ports (49160–49200) on `ba-turn`. In a
69-Device Session almost every allocation was refused (`Failed to create allocation, reason: .`:
the library drops a reason of 20+ bytes, as in "Allocation Quota Reached"/"Insufficient Capacity"),
so Devices that need the relay would find it full. A connection to a Peer now starts with STUN
only. A direct-path setup that times out or fails, an ICE failure, or an audio setup timeout calls
`ba_reception_sup:relay_needed/1`; for the next 10 minutes connections to that Peer also offer the
relays (`turn_servers/1`, used by `swarm_direct_path` and `ba_audio_route:ice_config/1`). Cost: a
Device that needs the relay connects one setup deadline (12 s direct paths, 15 s audio) later
than before. Not exercised with a real coturn here; unit tests cover the choice. Widening the
relay port range on the VM is still a separate step.

## Quiet status reports and honest send errors — 2026-12-13

Found on a live 69-Device Session. With debug on, every Device flooded an `audio_status`
record every 15 s even when all its counts were zero. A report is now skipped when it has
no events and the same capture/playback states and feed as the last one (the first report
after debug turns on always goes).

Eight Devices (an iPhone and the seven Linux Devices that are its only neighbours) kept
counting about 0.7 gossip `send_errors` a second. Those were not failures. The iPhone's
neighbour setups to Devices that are not its neighbours (23 timed out in 10 minutes, and
78 TURN allocations failed) are relayed by all seven neighbours, and each tried one direct
send to the target, counted it as an error and dropped it. The first direct try before a
relay fallback, and a relay's forward to a non-neighbour, no longer count as errors;
only a failed fallback does. The unanswered setups and the TURN allocation failures are
still open (below).

## Two forwarding priorities — 2026-12-13

Trace chat no longer has its own slow class: control stays priority 1 and all
chat, traces included, is priority 2. The measurements below that mention
priority 3 are history. A repair digest from a connected Device now counts as
hearing it, so a quiet Session (debug off) still meets; `session-membership`
passes 5 of 5 runs (it passed 1 of 4). `ba_reception_connection_tests` run in
their own process, since they use the eunit process as owner and its mailbox is
not empty after other tests.

## Stream setup names the publication — 2026-12-13

`tests/Audio/control/audio-relays.py` (16 audio Devices, two independent broadcasters,
target four) showed a listener losing one broadcast: its relay served the other
and never opened the second. Every Device publishes system audio as
`default-output`, and stream setup (`listen:`, `stream:`, `flow:`,
`observation:`, `seek:`, `feed:`) identified a stream by source key alone, so
a relay's two streams to one listener shared a topic, a `seen` revision
and a provider entry; the second replaced the first. Those topics now carry
`<source key>@<incarnation>` (`ba_stream_routing:wire/2`, `unwire/1`), and
providers are keyed by it. Topic limit 128 to 161 bytes. Old and new builds
cannot set up streams with each other.

Four full runs of the script, targets four and seven: three passed both with
no late, missing or jumping frames (mean relays 0.96-1.5 at four, 0.54-0.86 at
seven); one run had a listener at seven with no connection attempt at all
for one stream. That one is unexplained. 374 EUnit tests pass except the two
`ba_reception_connection_tests` failures that predate this change. New test:
one peer asking for two publications with the same source key.

## Neighbourhood simulation — 2026-12-13

Ran tests/Swarm/control/neighbourhood.cpp for 10,000 Devices, three seeds per
model and target. Every source reached every other Device on all 18 graphs.
Mean hops averages all ordered pairs excluding self. Mean furthest averages
each source's maximum. Max is the largest shortest path across all seeds.
A direct connection takes one hop and zero intermediate relays.

| Model | Target | Mean links | Mean hops | Mean furthest | Max hops |
| --- | ---: | ---: | ---: | ---: | ---: |
| joining | 4 | 8.00 | 6.57 | 9.78 | 13 |
| joining | 8 | 15.99 | 3.95 | 5.45 | 7 |
| joining | 9 | 17.99 | 3.76 | 5.20 | 6 |
| fixed | 4 | 4.00 | 7.73 | 10.07 | 11 |
| fixed | 8 | 8.00 | 4.78 | 6.00 | 7 |
| fixed | 9 | 9.00 | 4.53 | 6.00 | 6 |

Sequential joins approximate bounded introductions and admission, with no
churn or failed links. Fixed graphs control actual degree. Nine is hypothetical
because ba_neighbours caps the configured target at eight. These are ideal
shortest paths, not measured media routes or upper bounds on live paths.
No runtime settings changed. Local CSV in builds/test-artifacts/neighbourhood.
See tests/Swarm/control/README.md for reproduction and assumptions.

## Gossip delivery latency — 2026-12-13

One local 50-Device beamaudio Session, target four, actual mean 6.70.
All 50 published two equal-length chat probes per priority in interleaved
order. All 14,700 remote first receipts were present. The temporary test
CLI applied priority by probe tag. Times below are milliseconds from
publication to first acceptance by 25, 47 and 49 remote Devices. The first
three columns are means over 100 probes each.

| Priority | Half | 95% | All | All p95 | All worst | Regular copies |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2.82 | 6.09 | 6.76 | 7.85 | 8.40 | 28,311 |
| 2 | 2.78 | 27.00 | 32.11 | 38.70 | 42.82 | 17,270 |
| 3 | 63.20 | 141.82 | 171.07 | 222.74 | 253.89 | 16,696 |

Priority 3 saved 3.32% of regular copies relative to 2. Three signed
repair replays were recorded across the whole run, unattributed to priority.
Results measure loopback gossip delivery only. They exclude UI rendering,
media and WAN delays. No shipping policy changed. Local evidence in
builds/test-artifacts/gossip-load-fbwx4wnw/{latency,latency-summary}.json.
The 45-second setting was the post-send grace period.

## Selective forwarding — 2026-12-13

Priority 1 keeps immediate full forwarding for control. Priority 2 chat
relays immediately to two neighbours, priority 3 trace chat to one. The
remaining sends wait 21–40 ms or 81–160 ms respectively. Only an exact
duplicate from a waiting neighbour suppresses that copy on a stable link.
Origins still publish immediately to all neighbours. Health stays local.

Two isolated 50-Device CLI runs, target four, debug off, 70 normal chat
publications in each 45-second window. Both recorded 3,430 first remote
receipts and all 50 recorders counted 70 publications plus receipts each.

| Metric | Full (b113639) | Selective |
| --- | ---: | ---: |
| Mean neighbours | 6.54 | 6.38 |
| Outgoing envelopes | 19,849 | 12,702 |
| Sealed bytes | 6,649,271 | 4,408,490 |
| Chat copies published or forwarded | 19,438 | 11,711 |
| Duplicate chat receipts | 15,405 | 8,248 |
| Repair bytes included | 17,176 | 18,993 |

Bytes fell 33.70% including one selective-run replay. The selective graph
would require about 18,900 chat copies with full forwarding if stable,
giving an estimated 38.04% fewer copies on that graph. Link counts can
change during collection. Local evidence in builds/test-artifacts/gossip-load-le0ebyme.
No claim about WAN latency, battery use, media traffic or trace savings.

43 gossip EUnit tests passed. The 1,000-node simulation delivered a trace
with one link cut using virtual timer rounds. A separate open-link test
recovered 70 missing records while dropping every other digest. A check
averaged 248 microseconds wall time over 100 iterations including sealing
and fake transport. This does not isolate CPU use.

## Open-link gossip repair — 2026-12-13

Each Device rotates through connected neighbours, sending one encrypted
digest every ten seconds after a staggered start. A mismatch can return up
to 64 fingerprints from a random window. The checker requests up to eight
missing records. Replays use ordinary signed river delivery and revision
checks. Only live retained river records with unconditional forwarding
participate. Neighbour health, addressed traffic, now-only operations and
requests that stop once handled stay out. Loss waits for another round.
Larger inventories can take many rounds. Older builds cannot answer checks.

All 41 gossip EUnit tests passed. With a missed response setting and a
dropped first offer on a continuously open fake link, the next check repaired
the setting. Sealed bytes were 76 digest, 75 offer, 74 request and 323 replay
(548 total, plus 151 for the dropped round). The next check got no reply.

The 50-Device headless CLI run at target four (mean degree 6.66) recorded
3,000 samples in 60 idle seconds with debug off. All 300 sends were digests,
22,800 bytes total or 7.6 outgoing bytes/s per Device. No offers, requests
or replays. The prior baseline had unrelated traffic, so this cost uses
direct attribution. Counts exclude ICE, IP/UDP and media. After loss of a
12-link peer and a replacement join all 50 histories passed. Evidence in
builds/test-artifacts/gossip-load-lif_kyhp/idle.json. Deliberate loss was
tested in EUnit only. CPU and battery use were not measured.

## Debug-off traffic and peer loss — 2026-12-13

The headless 50-Device CLI run (including Monitor, target four, actual mean
6.28 neighbours) recorded 1,500 samples in 30 seconds. With debug off and no
audio there were 132 outgoing envelopes totalling 82,912 bytes, no periodic
health publications and no recorded river or neighbour broadcasts. This is
an idle baseline. Transport counts exclude ICE overhead and native audio.

After measurement the test killed a Device with 12 neighbours, then joined
a new identity. All 50 final chat histories contained exactly one copy of
each message sent before loss, after loss and by the newcomer. The test
checks eventual history, not time to delivery or uninterrupted connectivity.
The run cleaned up its own Devices and fixtures. Evidence is in
builds/test-artifacts/gossip-load-yn0feig8/idle.json.

All 40 gossip EUnit checks passed. The 10,000-node simulation reached all
9,999 receivers with one publisher link cut (29,999 handoffs). A separate
test confirmed that a reconnect replays the latest response setting and a
delayed older revision cannot undo it. Loss without a reconnect remains open.
No production forwarding or neighbour settings changed.

## Quiet report comparison — 2026-12-13

Two independent 50-Device CLI Sessions including the Monitor used local
Reception and SNTP, debug on, no audio capabilities and neighbour target four.
Every Device published twice during each 30-second recording. The baseline
used the chat publisher from a1104d6 with the same current instrumentation.

| Metric | Session-wide | Neighbour only |
|---|---:|---:|
| Mean neighbours at settled check | 6.40 | 6.66 |
| Outgoing envelopes | 26,234 | 656 |
| Outgoing envelope bytes | 18,373,060 | 356,864 |
| Signed report copies forwarded | 25,610 | 0 |
| Received reports excluding retained duplicates | 4,900 | 656 |

This saved 97.50% of sends and 98.06% of outgoing envelope bytes in the quiet
debug workload. The old run recorded 21,200 duplicate chat arrivals. The new
scope deliberately excludes distant listeners. Envelope counts include other
background traffic and exclude native audio and ICE. Each run formed its own
topology. No bandwidth claim for debug off or active playback. Devices and
fixtures were stopped. Local evidence is in builds/test-artifacts/gossip-load-_552s7cv.

All 39 gossip EUnit tests passed with BA_GOSSIP_NODES=10000. One report sent
to four neighbours took four handoffs versus 30,001 for Session-wide chat
reaching 9,999 other nodes. This uses separate forwarding states in one VM
with shared diagnostic tables and simulated lossless links. It exercises one
publisher at a time without testing discovery, congestion, timing or audio.

## Gossip measurements and quiet reports — 2026-12-13

The opt-in recorder now breaks down signed river and neighbour traffic by
topic family, direction, copies and bytes, including replay on new connections.
Duplicate and stale classifications use the retained revision. Existing
envelope counters still measure transport handoffs. With debug enabled, a
15-second interval with no queued events or overflow now sends a transient
signed health record to direct neighbours only. Incident summaries keep the
existing Session chat path. Older peers cannot display the new health topic.

All 46 gossip and audio trace EUnit tests passed, including one-hop delivery,
no greeting replay and duplicate measurement. No live traffic benchmark,
app rebuild or deployment. Audio forwarding and neighbour targets are unchanged.

## Graph stream sources and stacked levels — 2026-12-12

Each graph stream now names its source alongside its sender/receiver, including
parallel and backup streams. Source keys are taken from the tracked media
subscription/provider, preserved in local and collected graph reports and
validated as optional nonempty binaries up to 128 bytes. No media payload or
new control protocol crosses the native boundary. Existing reports without a
source key remain accepted by the updated runtime.

The graph uses red for default-output (On air), yellow for microphone, blue for
dsp / dsp: source keys, and neutral for other/unknown keys. Custom keys remain
visible as names. This is display classification; no DSP producer was added.
Dash patterns still identify backup/opening streams and the optional legend
explains the colours. Air/Mic/Out levels stack vertically within graph cards.

Validation: six focused graph UI tests and 33 receiver/connection-map EUnit
tests passed, including source publication, report validation/collection,
relay/parallel source labels, colours, legacy reports and stacked levels.
JavaScript syntax and diff checks passed. No app build, live restart,
deployment or automated visual review. Participating runtimes/shared UI need
rebuilding; physical-device appearance remains for manual validation.

## Compact graph controls — 2026-12-12

Reduced graph control text, padding and button heights independently of the
general app UI scale. At widths up to 600 px, a labelled hamburger button
expands/collapses the smaller controls with aria-expanded/aria-controls. The
legend is hidden on every opening and can be shown/hidden explicitly. Close
is a separate upper-right button outside the toolbar with a 44 px touch target
and safe-area spacing. Escape and dialog cleanup are unchanged. Existing
toolbar resize observation accounts for expanded controls/legend in Fit.

JavaScript syntax, HTML structure and diff checks passed. No app build,
deployment or automated visual review; iPhone/desktop appearance and touch
interaction remain for manual validation.

## Graph label size and Device glow — 2026-12-12

Stream labels now use the graph Device name font size and zoom scale instead
of a fixed 12 px. Label backdrops and parallel-route spacing scale to fit.
Graph Device names use a consistent size, including the local Device. Cards
have a subtle diffuse glow in the outline colour, red for active sources and
the graph's neutral outline colour otherwise. Usage docs describe the changes.
JavaScript syntax and diff checks passed. No app build, deployment, automated
visual review or additional test suite; visual validation remains manual.

## Response-time confirmation in the UI — 2026-12-12

The shared Device view stream omitted the response-setting revision while the
UI required a changed revision to confirm Automatic. Calibration could reach
400 ms successfully, then show "The Device has not confirmed the response time."
after 22 seconds. The stream now preserves the revision for web and native hosts;
measurement-only fields remain excluded. No calibration/audio behavior changed.

The focused regression failed on the missing revision before the fix and now
passes, including a revision-only change at an unchanged 1500 ms setting.
`rebar3 eunit --module=ba_view_stream_tests` compiled and passed all three tests.
No app build, live restart, deployment or visual validation was performed.
The app hosting the UI's Device runtime needs rebuilding/restarting.

## Automatic Response-time recalibration fix — 2026-12-12

Read-only public CLI snapshots confirmed Automatic true, actual setting 1500 ms,
Web measured 79 ms and native Mac measured 70 ms. Both Macs were playing; only
the iPhone held grant, so it was the designated writer. The iPhone was not
playing and retained a small decaying measurement aggregate. Source inspection
confirmed that healthy receivers suppress response gossip, while lowering uses
the writer's own fresh observations (12 s freshness plus analysis requiring a
newer sample). This leaves a broadcasting/non-listening writer without fresh
healthy-listener input and can hold the setting at its initial 1500 ms. Those
Mac means would yield the existing 400 ms Automatic floor with fresh input.

Implemented:

- Every Automatic selection writes a fresh response-setting revision at 1500 ms,
  including repeated selection. The existing two-field wire value is unchanged;
  response-setting records now retain fresh revisions even for an equal value.
- Automatic resets clear old observations/restart initial analysis. Listener
  startup, automatic setting changes and post-network-settling recovery open a
  bounded 16-second measurement window; healthy reports can refresh once per
  second, using the existing Trickle schedule (at most three seconds apart).
  This supplies fresh low-delay observations to a non-listening writer. Outside
  that window healthy reports stay quiet; emergency increases remain available.
- The shared UI accepts tapping the already-selected Automatic control and
  waits for a changed setting revision before confirming it. Manual settings
  remain pinned. No background periodic recalibration was introduced.

Validation: all 19 focused policy EUnit tests passed; core compile, JavaScript
and Python syntax and diff checks passed. Registered
`audio-backup-integration.py --automatic-calibration` and ran it with four real
CLI Devices, local Reception/SNTP, native tone/null output and 20 ms batching.
It passed 350 ms / wait two seconds / select Automatic twice at 1500 ms / lower
to 400 ms, reselect Automatic at 400 ms / reset to 1500 / lower to 400 again,
then an on-air listener without grant requesting the same through the separate
capture-only grant holder. The controller had no native speaker; its measurement
count came from listeners. All three native listeners followed 400 ms. Evidence:
`builds/test-artifacts/audio-backup-dbw31pxs/automatic-calibration.json`.

No live Session settings, app restart, product build/deployment, commit or push.
The iPhone controller and listening app runtimes need rebuilding. Physical
speaker continuity across deliberate budget changes and touchscreen interaction
remain manual checks; the test asserts policy/propagation rather than no jumps
during a requested Response-time change.

## 20 ms native receive batching — 2026-12-12

- Shared config now supplies `audio_packet_batch_ms => 20` (integer 0–1000,
  engine startup; zero restores immediate RTP wake-ups). It takes effect only
  with `audio_packet_wait_experiment` enabled. The native queue preserves packet
  bytes and original arrival times. No PCM/encoded media crosses Erlang.
- The packet worker sleeps through ordinary RTP arrivals for at most the batch
  window, half the configured secondary-switch threshold, and the next native
  stream deadline. Pending recovery or a wait of 2 ms or less restores immediate
  RTP wake-ups. Timing/recovery requests, capture, commands and half-full-queue
  pressure wake immediately. Hardware callbacks and packet sizes are unchanged.
  This batches media processing, not the connectivity thread or radio interrupts.
- `packet_worker` adds configured batch time, media packets/batches, maximum
  batch, cumulative/mean/maximum queue time and native queue deferral/pressure/drop
  counts. Native component checks passed for coalescing, timestamps, timing/NACK/
  capture/control bypass, urgent RTP and queue pressure. A 20 ms Response-time
  case reduces the wait to 2 ms, so batching does not impose a 20 ms minimum.
- Core Erlang compilation, macOS native build, config/syntax checks passed.
  Built the engine separately at `builds/test-artifacts/packet-batch-engine/` to
  avoid replacing the user's currently playing executable.
- CLI-only four-Device test at 200 ms passed with 20 ms batching: baseline cadence,
  50/500/5000 ms interruptions, first backup in 25.3–39.1 ms, primary promotion
  within 4 s, retained primary after restoration, periodic debug chat and zero
  additional missing frames/late packets/playback jumps at all three listeners.
  No native queue drops. Artifacts: `builds/test-artifacts/audio-backup-mnr5o_m_/`.
- A separate immediate-arrival baseline (`--packet-batch-ms 0 --baseline-only`)
  passed using the same engine and 200 ms Response time. Receiver turns:
  236–258/s without batching versus 54–56/s with 20 ms batching (about 78% fewer).
  Media packets/batch: 1.11–1.35 versus 5.01–5.27. Mean queue time: 0.01–0.02 ms
  versus 10.54–10.76 ms. Sender turns stayed about 112–113/s; capture is not batched.
  Baseline artifacts: `builds/test-artifacts/audio-backup-p7og1qr7/`.

Not deployed or enabled in the user's already-running engine; no Device/app
restart, product build, commit or push. iPhone/Linux/Windows, 10-Device sweep,
physical speaker timing and power savings are not validated in this change.

## Reception lookup excludes disconnected contacts — 2026-12-12

- Live public CLI inspection confirmed Mac Web and Mac were working neighbours
  in both directions, with increasing received counts, after the reported delay.
  Both logs showed repeated setup deadlines against old IDs with zero remote
  candidates/received packets. The Mac still searched for its four-neighbour
  target despite having the other two live Devices connected.
- Found a concrete service defect: capability lookup sampled retained offline
  advertisements for up to five minutes. Its eight slots could all select shut-down
  Devices. Lookup now requires a live connection process before sampling; presence
  uses the same predicate. Offline bookkeeping/expiry and the wire protocol remain.
- Updated the disconnect/re-authentication check and added 30 stopped/two live
  owners. Both assertions failed before the fix; all six focused Reception tests
  passed afterwards (`mix test test/reception_test.exs`).
- After the owner pushed, deployed exact commit `639abc4` to the shared Render
  Reception; deploy `dep-dceqt7a9lscs73ensad0` reached `live`. `/health` returned
  HTTP 200 with protocol 1. Mac Web reported Reception connected with no error
  and a working iPhone neighbour. The native Mac app had shut down before the
  deployment finished; process inspection confirmed it was not running, so its
  reconnection remains unverified. No post-deployment mass-shutdown join test or
  changed Device settings. Sockets can still take time to detect abrupt network
  loss; this fix excludes disconnections already detected by the service.

## Full-screen graph UI — 2026-12-12

- Removed the graph dialog's outer margins, frame and plot border. The canvas
  fills the viewport behind an upper-left legend/control overlay, which wraps
  and respects safe-area insets. Moved zoom/Fit and Connections into that bar.
- Reduced canvas line width from 3.2 to 2.08 CSS pixels. Audio routes now show
  sender → receiver instead of repeating the capture source; parallel streams
  share one label per direction. Rotated labels stay upright and arrows follow
  the route. Short links reveal labels on zoom; full details remain in Connections.
- Fit/zoom account for the wrapping toolbar. Original capture source remains in
  the connection details, including for relays.
- Follow-up: replaced the close glyph with a visible Close label and a minimum
  44-pixel touch target. Existing dialog submission handles touch and keyboard
  closure through the same cleanup. Diff checks passed; this small follow-up
  has not been built or tested on a touchscreen.
- All 17 focused graph activity/layout/viewport tests passed, including relay
  endpoint labels, repeated streams, reverse direction and toolbar-aware Fit/zoom.
  JavaScript syntax and diff checks passed. No automated visual review, product
  build, deployment, commit or push; visual/device acceptance remains manual.

## Shared iPhone defaults and wait experiment enabled — 2026-12-12

- Set `audio_packet_wait_experiment => true` in the shared master `device.config`.
  The engine fallback remains false when no configuration supplies a value.
- AVOIN's iOS Xcode resource phase now copies the current core master into
  `runtime/device.config` in the app bundle, regardless of prepared-resource age.
  The app checks it exists and sets `BA_DEFAULT_SETTINGS` before BEAM starts.
  This uses the existing Device settings reader; saved settings retain precedence.
  Linux lab deployment already distributes the same master configuration.
- Verified Erlang config syntax/value, Swift parse and Xcode project plist syntax.
  Executed the configuration-copy part of the actual Xcode phase against a stale
  prepared config and paths containing spaces: packaged output matched the current
  master. No full app build, phone/Linux deployment or live-device confirmation.

## Packet-thread wait experiment — 2026-12-12

- Added system runtime setting `audio_packet_wait_experiment` (initially false;
  now enabled in the shared master config as described above).
  At 200 ms Response time and fraction 0.2, received streams can wait up to
  20 ms, interrupted by packets, captured audio or control. Recovery/probe
  deadlines shorten the wait; pending repairs retain 2 ms checks. Zero fraction
  retains 2 ms polling. No receivers permits a one-second idle wait; capture,
  network, reporter and commands still wake it. Render callbacks are unchanged.
- Native debug data now carries cumulative packet turns, signalled/time-out
  returns, wait/work time, maximum wait and scheduling overshoot, current limit,
  host timestamp and notification counts by source. `audio_streams.packet_worker`
  and opt-in Device measurements expose it. Intentional waiting no longer
  contributes to packet-thread stalls; scheduling overshoot still does.
- macOS CLI/native build passed. Native component checks passed for pre-wait
  signals, coalescing, cross-thread wake-up, half-threshold/deadline limits,
  existing SRTP/recovery behavior. Four measurement EUnit tests passed.
- CLI-only four-Device 200 ms recovery test passed with the experiment enabled:
  50/500/5000 ms primary blocks, first backup in 35.3–35.6 ms, zero additional
  missing frames/late packets/playback jumps at all three listeners. Sustained
  primary promotion, retention after restoration and periodic debug chat passed.
  Artifacts: `builds/test-artifacts/audio-backup-bfmsjocp/`.
- Short local steady-state comparison: disabled baseline listeners had roughly
  602–616 turns/s and 368–373 polling timeouts/s; enabled listeners 238–253
  turns/s and about 3 timeouts/s. Sender turns fell from about 397 to 112/s.
  Baseline artifacts: `builds/test-artifacts/audio-backup-15p0ocjg/`. Measurements
  are short local runs, not battery or physical-speaker measurements.
- Before receive batching, a read-only live Mac Web sample while the iPhone streamed audio: three public
  CLI `audio_streams` snapshots across 20.203 s confirmed `experiment: true`,
  Response time 1500 ms and preferred maximum wait 150 ms (deadlines can shorten
  it). Wait-time delta 20,000.366 ms (98.995% of elapsed), work-time delta
  199.964 ms, 5,407 turns, 5,347 signalled returns and 60 timeout returns
  (2.97/s). Mean wait 3.699 ms. Notifications: 5,208 network, 189 control,
  zero capture. Source notifications can coalesce; they are not wake counts.
  Playback advanced 5,050 packets and 20,203 ms in its longest continuous run;
  missing frames, late packets and jumps each increased by zero. Raw bounded
  snapshots and derived intervals are in
  `builds/test-artifacts/packet-wait-live-iha8r2n6/{samples,summary}.json`.
  No configuration changes, engine restart or extra measurement process.
  Wait/work are elapsed-time accounting, not OS CPU or battery measurements;
  no other engine thread or iPhone thread was sampled.

Not validated on iPhone, Linux or Windows; no product-app build/deployment or
commit. Packet batching and radio power management are separate future work.

## Device measurements, debug setting and iPhone findings — 2026-12-12

Implemented (unit tests pass; the one failing eunit test,
`ba_audio_restore_events_tests:idle_receiver_has_no_periodic_wakeup_test`, fails
the same way without these changes):

- Opt-in volatile Device measurements (`beamaudio measure`), and a native
  measurement cpp helper (`measurement/measure.h`) whose counters ride in
  `audio.measure` and, on the iPhone, in the shared ring. See AUDIO_ENGINE.md.
- The Device's audio report to chat is one status line every 15 s, not a line per
  packet incident. It includes the capture feed (`Feed: app N buf, Z/S non-zero,
  drops D; mic M, video V.`, `Feed: n/a.` when the engine reports none).
- New Device setting `debug` (device.config, default false). A Device gossips its
  audio report only while it is on; the chat's "Show debug messages" switch is
  that setting; Device API method `debug` gets/sets it. Reason: a large Session
  must not carry diagnostic traffic by default. Test Devices set it on (the
  audio-backup integration check does).
- `cli-measurements-integration.py` asserts bounded gossip after three Devices
  join (at most 60 envelopes each way, at most 15 more in 5 s idle; measured
  about 15 and 2).
- Build scripts end with `BUILD SUCCEEDED: version 0.N (BEAM-Audio <commit>)`;
  N is the AVOIN plus BEAM-Audio commit count, also shown on the web page.
- `Runtime.xcconfig` links ScreenCaptureKit for devices only, so the iOS
  Simulator build links (the simulator app starts its UI but its embedded Device
  did not come up; not investigated further).

Findings:

- The Music app is silent in a system broadcast: app-audio buffers arrive but all
  samples are zero (local, non-DRM file); Photos audio works and streams well to
  the Mac. See AUDIO_ENGINE.md. Not fixable from AVOIN.
- A fresh Session of three Devices exchanges about 15 gossip envelopes. A live
  Session showed about 5,800 envelopes (3.6 MB) when a Device joined: stored
  per-packet trace records (one-hour lifetime, `chat:<id>`) from before the 15 s
  summaries. Steady state is about 1 envelope per second per neighbour. A
  shorter trace lifetime (about 10 minutes) is proposed, not done.
- iPhone UI freezes of 10 to 90 s after the first tap: the phone's log showed
  "Erlang ran N ms late: every process waited" and the engine's packet thread
  waiting the same time, so the whole process was paused. They disappeared when
  the app ran without the Xcode debugger and hang detection. Treat as a debugger
  effect, not an app bug; measure with the app launched from the home screen.

Not done: committing, deploying the debug setting to the iPhone, confirming the
Delay column's gaps in the monitor (it shows a Device's reading only while one
was gossiped in the last 160 s; `~` marks one older than 7 s).

## Confirmed iPhone PCM-copy failure and local fix — 2026-12-12

The live investigation found a definite bug in the ReplayKit upload extension:
`CMSampleBufferCopyPCMDataIntoAudioBufferList` ran before the destination
`AVAudioPCMBuffer.frameLength` was set. Its AudioBuffer mDataByteSize was zero,
so the copy failed and the extension silently returned before writing frames
to the shared ring. No first capture anchor reached the app's engine; the
provider then could not answer stream-description requests and both sides
repeatedly timed out. The Mac had received the publication and had a pending
subscription, but no speaker stream or output callbacks.

Reproduced with real AVFAudio/CoreMedia buffers on this Mac, using generated
constant sample values (no user audio): original ordering returned -12731 with
0 destination bytes; setting frameLength first returned noErr with 1536 bytes
and preserved sample value 0.125. Source and command output are retained in
`/tmp/ba-pcm-copy-check.m` and `/tmp/ba-pcm-copy-check`. Corrected the order in
`src/Audio/native/audio_engine/adapters/iOS/BroadcastExtension/BASystemAudioHandler.m`.
Copy errors now log their OSStatus once per extension instance to the native
console; no audio samples enter logs or Erlang. The iOS arm64 source passed
`clang -fsyntax-only` with the current iphoneos SDK (one existing unused
converter-block parameter warning). `git diff --check` passed.

The user reports local Music playback becomes silent under active capture,
returns while the Control Centre broadcast-options sheet is open, then becomes
silent in normal views. The user confirmed that this is the broadcast-options
sheet. A self-recorded Photos video remains audible on the iPhone; the user
suspects Music may be routed to a different output. The observed PCM-copy
bug is independent of whether Music is capturable; this investigation does not
establish the separate cause of Music's local silence. Photos comparison
snapshots are retained under `/tmp/ba-photos-*`.

Fix is source-only: no app build, signing, install or deployment performed.
Rebuild/deploy the iPhone app including its broadcast extension, restart the
broadcast and compare with the Photos source; then use Inspector capture
progress, provider-open and Mac packet/playback counters to verify live success.
This check has not yet proved an end-to-end live audio connection. The earlier
ring-file access restriction remains; no bypass or user audio download occurred.

Timing and CLI discussion were recorded in PLAN, with no wire-timing or CLI
syntax implementation in this investigation. Current capture publishes the
sample-to-capture-time mapping; each playback engine applies the shared
signed Session Response time. The proposed next design is an authoritative
presentation mapping (plus revision/effective sample), preserving receiver
clock conversion and hardware latency accounting rather than adding absolute
timestamps to every packet or dropping capture provenance.

## Live iPhone system-audio investigation — 2026-12-12

Inspected the current PCS Session through `beamaudio monitor`, an audio-disabled
observer visibly labelled Inspector, remote state reads and bounded runtime-log
tails. The Mac and iPhone have connected control paths and share the fixed
5000 ms Response time. The Mac has the iPhone's publication but its subscription
remains opening, with no speakers or output callbacks. Both media workers
repeatedly reach `engine_setup_timeout`. The iPhone's provider reports a direct
media ICE connection but remains `open: false`.

The iPhone's shared trace includes `capture_no_progress`; the capture never
provides the first-frame anchor required by `ba_audio_capture` to answer a
stream-description request. Thus the ON AIR/running label currently proves
capture startup acceptance, not advancing captured audio. The connected app
and broadcast-extension processes were observed through Xcode's devicectl.
A diagnostic option enabled bounded iPhone analysis/meters, without changing
capture or speaker consent. The Inspector remains available for follow-up.

The user reports Music becomes inaudible while capture is active, returns
while checking capture state, then disappears in normal views. This adds an
audio-session/ReplayKit/source interaction question; it does not prove a DRM
restriction or a specific engine defect. Pending comparison: a self-recorded
video in Photos while broadcasting, and identifying which capture-status view
restores Music. Apple documents that some apps disallow audio/video capture.

The Xcode file service refuses the root-level `system-audio.ring` because its
file-access domains allow only Library/Documents/tmp. No bypass attempted and
no ring payload obtained. One earlier app-metadata query was blocked by the
automatic approval review's usage-limit failure; after the user resumed, CLI
and devicectl checks succeeded. No app pause/relaunch, source fix, build or
deployment performed during this investigation. Native ReplayKit delivery,
conversion success and ring-reader progress are not separately exposed by the
current diagnostics, so the exact failing boundary remains unconfirmed.

Evidence: `/tmp/ba-phone-state.json`, `/tmp/ba-mac-state.json`,
`/tmp/ba-phone-runtime.log`, `/tmp/ba-mac-runtime.log`,
`/tmp/ba-inspector-snapshot.json`, `/tmp/ba-resume-monitor.json` and the
`/tmp/ba-ring-read.txt` file-access refusal. These are local diagnostic reads,
not proof of physical playback or a successful capture.

## Configured one-fifth trigger and shared trace diagnostics — 2026-12-12

Implemented the requested response-time-scaled trigger and shared diagnostics.
Faster/parallel recovery, packet-size changes and battery optimisation were not
implemented; PLAN records battery optimisation as "to be considered".

### System-level trigger configuration

`secondary-switch-fraction` is a runtime config entry in `device.config`, default
0.2, validated as a number between zero and one, inclusive. The Device sends
it to its native engine at startup. No UI settings or controls were added.
Preferred gap threshold is `max(Response time * fraction, packet duration +
4 * jitter)`. Native deadline/headroom and existing pending/history capacity
can shorten the wait; the CLI exposes the configured fraction and effective
`arrival.overdue_after_ms`. This normally yields 40 ms at 200 ms and 1 s at
5 s, measured from the last original arrival. Inference never requests a packet
before its expected production time, even with no remaining playback budget.

Continuous-primary promotion follows persistent original silence (twice the
preferred/history-bounded trigger, at least two packet durations). A short
playback budget alone cannot falsely mark a healthy primary stalled. The
existing 2 ms packet-loop wait, primary-first requests and RTT retry policy
remain. Normal sequence gaps now register up to the existing 256 pending
sequences, so delayed-trigger catch-up is not limited to 64 sequences per gap;
the per-NACK limit remains 64.

### Shared trace diagnostics

Native incident counters use bounded atomic storage and record no payloads,
format no text and send no messages from audio callbacks. The existing reporting
thread carries cumulative counts, latest native timestamp/position/detail and
mapped Session microseconds. The engine owner publishes deltas, avoiding
repeated reports for unchanged counters. A report can summarise several
incidents; its native timestamp/position identify the latest recorded one.

Coverage includes suspected gaps, requests/receipts, unavailable history,
retry/deadline/queue exhaustion, missing playback frames, late/early/unmapped
packets, authentication/replay/format/decode failures, primary stalls/changes,
source clock/timeline adjustments, playback repositioning and callback gaps,
capture overruns/discontinuities, oversized encoded packets, send failures and
resampler failures. A received recovery packet is deliberately labelled
`recovery_received`; separate late/missing-frame events establish usefulness.
Capture hardware timeline discontinuity and source clock adjustment are separate
observations. Runtime hooks add clock steps/slews, explicit lifecycle/stop/hold
changes, control/transport failures, engine exit, scheduler/GC notices, suspected
missing engine reports/output callbacks/capture progress, and recovery notices.
iOS route/interruption/activation/resume notifications are instrumented in source.

`ba_chat` coalesces repeated trace reports in a bounded 128-key queue and flushes
up to four summaries per 250 ms, with a separate overflow notice. Distinct
runtime-stall causes and failed transport connections retain separate identities.
Trace records use existing signed Session `chat:` gossip with an explicitly
validated trace envelope. All updated participants receive them. Entries keep
`level: debug` for existing UI filtering and carry `trace_level: trace` plus
structured fields; ordinary chat display remains uncluttered. No UI setting was
added. Erlang/engine suspected hangs are labelled suspected; measured outcomes
and intentional adjustments are labelled observed. UTC timestamps in text and
Session microseconds in metadata support correlation, without claiming causality.

### Validation and limits

- Erlang compilation, native engine compilation/linking and native SRTP/cadence/
  recovery checks passed, including 40 ms/1 s scaling, a non-default fraction,
  expired-deadline diagnostics and no premature prediction at a zero budget.
- 57 focused EUnit checks passed across trace, chat, stall, feed and gossip
  modules: `/tmp/ba-trace-final-unit.log`. These cover signed-envelope validation,
  delta suppression, burst counts, distinct stall causes and safe handling of a
  refused native command. No full regression was run.
- The full four-Device CLI test passed at 200 ms/default fraction: no new missing
  frames, late packets or playback jumps at any listener during 50/500/5000 ms
  drops and sustained promotion/restoration; effective threshold 40 ms.
  Another Device received 23 trace incidents from the monitored receiver.
  Evidence: `builds/test-artifacts/audio-backup-ehc0ohwj/remote-traces.json` and
  `/tmp/ba-fraction-trace-200.log`.
- The five-second response/sustained CLI case passed with effective threshold
  1000 ms, no new missing/late playback or jumps, 251 backup-recovered packets,
  stable promotion/restoration, and 11 remotely received trace incidents.
  It waits beyond delayed playback before asserting continuity. Evidence:
  `builds/test-artifacts/audio-backup-tp17iq9x/` and
  `/tmp/ba-fraction-trace-5000.log`.
- A real CLI baseline with runtime fraction 0.3 passed; all receivers read back
  0.3 and a 60 ms effective threshold at 200 ms. Evidence:
  `builds/test-artifacts/audio-backup-3pee8rqy/` and `/tmp/ba-fraction-config.log`.
  All test Devices and fixtures stopped. `git diff --check` passed.

Validation was on this Mac with native null output and real local ICE/SRTP.
Hardware faults, platform notification hooks and every rejection path were not
fault-injected. iOS hooks have not been built or tested on a phone; Windows/Linux,
remote networks, listening and physical speakers remain unqualified. No product
app rebuild or deployment. Old runtimes reject the extended trace envelopes and
need updating to receive them. A frozen whole Device cannot announce its own
freeze until it resumes, and faults already in the source or outside observable
hardware boundaries may have unknown causes. Queue overflow is visible, but
trace summaries are not a lossless per-packet flight recorder.

## Backup retries, primary health and independent paths — 2026-12-12

Implemented the three approved changes incrementally, preserving the existing
native media/control boundary and Erlang resume/hold routing mechanism.

1. Native recovery retains missing sequences across newer arrivals and rotates
   retry rounds over inputs. Spacing is twice the measured source clock-probe
   RTT, clamped to 5–100 ms (30 ms before a reading). Recovery stops at the
   packet's estimated playback deadline, including output lead, the Response
   time age cap, or 16 requests. The existing bounded pending list remains.
   Deadline/sequence-wrap/retry native unit checks passed. The focused CLI run
   with retries alone recovered 1244 backup packets with zero new missing/late
   frames or jumps at all listeners; primary promotion still failed, isolating
   that separate issue. Evidence: `builds/test-artifacts/audio-backup-m33998rl/`
   and `/tmp/ba-retry-stage.log`.
2. The native packet loop detects primary-original-packet silence after warm-up
   using half the Response time, capped at 100 ms and floored at four packet
   durations. It sends bounded `input_stalled` notifications through the
   existing reporter thread. Erlang invokes existing standby resume/hold
   commands; native `input_source` confirms actual original delivery on the
   new connection. Repairs cannot make the failed primary appear healthy.
   The focused promotion/restoration case passed without missing/late audio
   or jumps. Evidence: `builds/test-artifacts/audio-backup-ssc15nax/` and
   `/tmp/ba-promotion-stage.log`.
3. `feed` now includes bounded path vectors: at most eight unique Device IDs,
   origin first and provider last. Erlang derives its advertised path from
   native-confirmed input and the provider's path, rejects paths containing
   this receiver, and withdraws held routes when that dependency changes.
   Direct origins are preferred among confirmed candidates. A discovery wait
   for an unconfirmed origin blocked an available relay in the first system
   run; that wait was removed. Confirmed independent relays remain usable.
   `audio_streams.inputs` exposes the declared provider paths through the CLI.
   The system scenario asserts independence for registered inputs at baseline
   and after recovery/restoration. No media or arbitrary process access added.

Final full CLI run PASSED: baseline intervals 3.668/3.643/3.763 ms against 4 ms;
first backup recovery 22.9/22.9/24.7 ms during 50/500/5000 ms interruptions.
The sustained case promoted a different Device while blocked and retained it
on restoration. Every listener had zero additional missing frames, late
packets or playback jumps; registered provider paths excluded their receiver.
Evidence: `builds/test-artifacts/audio-backup-rkiyafde/primary-switch.json`,
numbered CLI replies/Device logs alongside it, and `/tmp/ba-backup-final.log`.
All test Devices and fixtures stopped. Erlang and native engine compilation
and the focused native unit checks passed; the receiver/feed EUnit modules
passed 24 cases, including dependency rejection/withdrawal and path validation.
No full regression or product deployment.

Limits: one Mac, real local ICE/SRTP, native null output and a warmed stream.
No remote-network, Windows/Linux/iOS or physical-speaker qualification.
Paths are trusted routing declarations and do not establish physical link
independence. Updated relays must advertise paths; old relay confirmations
without paths cannot be selected. Direct origins retain a known one-node
path. Mixed-version relay operation is not qualified. The sender's separate
CLI `audio-flowing` counter issue remains as recorded below.

## Sustained primary promotion test — 2026-12-12

Added a separate case to the existing four-Device CLI test: block the current
primary RTP input for 5 s, observe for up to 4 s while still blocked, require
another Device to become the continuous primary, and check retention after
the old path returns. Backup retransmissions alone do not count as promotion.
`--primary-switch-only` selects the new case after baseline; the default now
runs it after the existing recovery cases. Four seconds is a test deadline,
chosen to allow the current 2 s freshness threshold plus periodic checks; it
is not a measured or newly implemented switching guarantee.

The existing owner-local `audio_streams` read now adds `source_peer` by mapping
the native source connection to the receiver's published Device connection
metadata. This prevents a new ICE connection to the same Device from being
mistaken for promotion to another Device. Routing and native recovery policy
were not changed for this test.

Focused run: `python3 tests/Audio/control/audio-backup-integration.py
--primary-switch-only` FAILED on this Mac. Baseline cadence passed at
4.001/3.789/3.934 ms against 4 ms expected. No other Device became primary
within the 4 s observation window. The monitored listener recovered 597
backup packets but accumulated 124224 missing frames at 48000 Hz (2.588 s of
missing audio); no new late packets or playback jumps. Both other listeners
had zero missing frames/late packets/jumps. Original/observed/restored source
Device IDs are identical. The initial assertion failure was playback
continuity; the saved summary separately confirms no primary promotion.

Evidence: `builds/test-artifacts/audio-backup-w85zulgt/primary-switch.json`,
numbered CLI replies/Device logs in that directory, and
`/tmp/ba-primary-switch.log`. All test Devices and fixtures stopped. Erlang
compilation and `git diff --check` passed. No native changes/build, production
policy fix or full regression in this follow-up. The new assertion remains
failing; the previous successful recovery run does not qualify every topology.
Post-restoration retention cannot be validated until promotion succeeds.

Next: inspect primary-path freshness separately from total stream progress,
and explain the missing playback under this real topology before changing
routing. No blanket conclusion about neighbour-selection correctness follows
from this single run.

## Native arrival measurements and CLI backup recovery — 2026-12-12

The native receiver now measures smoothed packet interval and transit-time
variation using new original packets only. Once 16 intervals are measured,
the existing 2 ms packet loop can infer an overdue tail from RTP packet cadence
without waiting for a later sequence number. Inferred sequences enter the
existing bounded NACK/history path; the primary is asked first and other inputs
30 ms apart. Recovered packets and duplicates do not distort the estimator or
promote a held backup to primary. This supplies history throughout a primary
outage; the separate Erlang continuous-route switching policy is unchanged.

Owner-local `beamaudio call device` methods `audio_streams` and
`interrupt_audio` expose bounded native measurements and a timed 1–5000 ms
primary-RTP drop. No media payload crosses Erlang. ICE, RTCP, signalling,
backup inputs and other Devices stay running. The fault restores on the native
clock, with first-drop/first-backup timestamps and a dropped-packet count.

`tests/Audio/control/audio-backup-integration.py` replaces the manual four-engine
forwarding scenario (`audio-engine-sync.escript --forwarding` now delegates).
It starts/controls/reads exactly four real CLI Devices, one ON AIR and three
listeners, with native null output and a fixed 200 ms Response time. It asserts
average packet interval within 75–125% of the source interval, then drops one
listener's primary RTP input for 50, 500 and 5000 ms. Every case requires actual
backup-history recovery within 200 ms, inferred overdue packets, continued
packet progress, and no new missing frames, late packets or playback jumps at
any listener. `--baseline-only` omits interruptions. The shared runner discovers
the test. Core instructions now require CLI Device lifecycle/control/reads in
system tests; older probe tests are to be migrated when worked on.

Validation on this Mac: Erlang compilation, native engine compilation/linking,
the native SRTP/arrival/recovery unit check (including inferred loss and sequence
wrap), and the full CLI scenario passed. The initial cadence-only run measured
3.72–3.83 ms against 4 ms expected, with zero missing/late playback. The full run
measured 3.73–3.91 ms; first backup recovery was 49.6, 48.0 and 48.5 ms, with
8, 119 and 1246 backup-recovered packets respectively. All listeners had zero
additional missing frames, late packets or jumps. Evidence:
`builds/test-artifacts/audio-backup-_ohk84df/` and
`/tmp/ba-backup-integration.log`. All test Devices/fixtures were stopped.
`git diff --check` and test catalogue discovery passed. The build script's
process-substitution log filter was blocked by the sandbox; the same compiler
and linker flags were used with ordinary log output, then dSYM/signing.

Validation limits: only this host, real local ICE/SRTP and software null-output
playback. No Windows/Linux/iOS build, remote-network qualification, physical
speaker measurement, deployment or full regression. The CLI sender's existing
`audio-flowing` predicate reports zero broadcast block progress despite actual
successful delivery; this scenario waits on all three listeners instead and
records native packet progression. That separate sender readiness issue remains.

## Quiet gossip: no level notes, delay reports only as a cry for help — 2026-12-09

Devices no longer gossip `levels` or `levels_interest`: any watcher (UI,
CLI Monitor) made every Device announce its meters to the whole Session up to
once a second. Graph and Monitor levels now come from each Device's own graph
report. Older Devices' level notes are rejected as unknown topics. The
publication record keeps `refresh_levels` (always false) so older Devices
still accept publications.

`response` delay reports are sent only when a Device's delay plus Automatic's
margin exceeds the Response time in force (was: every 6 s from the slowest
listeners even when nothing changed). Automatic can still raise the setting at
once; lowering now uses only the writer's own measurements.

Remaining timed gossip during steady playback: none found in standby routing
(one active route, one held). The duplicate-detection feed mode still resumes
a held route every 5 s to test it (`ba_audio_feed` `?PROBE_MS`); it is used
for inputs registered without a standby flag. Not changed; needs a decision.

## TURN relay, path diagnostics and Reception pings — 2026-12-08/09

Both iPhones never became neighbours of the ThinkPad (on a work network). The
new failure log showed why: no `relay:` candidates on either side, one inbound
check answered, no responses back, all pairs failed. Reception on Render had no
TURN relay (no `BA_TURN_SECRET`, and Render takes no public UDP).

Deployed coturn on its own Azure VM (`ba-turn`, resource group `ba_turn`,
Sweden Central, Standard_D1_v2 because school policy allows only the lab
sizes; UDP 3478 and 49160–49200 only, no SSH). `start.sh` skips its own coturn
with `BA_TURN_LOCAL=0`; Render runs commit 1bb39e6 with the relay settings.
A trailing newline in the Render secret first made every allocation fail with
401. Verified afterwards: the ThinkPad offers a relay candidate and the CLI
graph shows both iPhones as direct neighbours of the ThinkPad, reported by
both sides. The Monitor's own allocation answer arrived as an ExICE "Unknown
msg", so it offered no relay itself; it connected through the ThinkPad's.

Path diagnostics: a failed direct path now logs the ICE summary (candidate
types, pair states, check counts); the summary never crashes the path owner.
CLI read failures print their reason. Graph reports carry each Device's IPv4
LAN addresses (at most 4); older Devices reject reports with the new field.
`monitor`/`new device --relay-only` makes neighbour paths use relays only.

Reception pings each connection once every 60–90 s at a random time (was
every 15 s, all on the same schedule), under the roughly 100 s idle limit of
Render's proxy; its idle timeout is 180 s and TCP keepalive cleans up vanished
Devices. Reception tests pass; not yet deployed. The load test now kills its
Devices and services at the end (`--keep-running` keeps them), and
`new device` rejects a bad `--timeout` before launching a runtime.
The [join-only proposal](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented)
(Reception used only while joining) awaits review.

Seen but not fixed: the CLI endpoint serves one request at a time, so one hung
request refused all later reads (`econnrefused`); a later Monitor runtime died
at 23:17 with no log line or crash dump. 108 CLI runtimes started 08:32 kept
running without process records.

## Device cards, metadata and neighbour-search verification — 2026-12-08

The UI graph now uses the same os-device view and action renderer as list rows;
existing playback/actions retain their normal availability and permissions.
Edges stay on canvas; cards are accessible DOM controls positioned by the same
layout/viewport. Live pauses automatic collection, in-flight rendering and layout
motion; zoom/pan and manual Refresh remain available. Running microphone/system
capture gets a red outline in list/graph and an ANSI red box in the CLI monitor.
Graph activity uses existing native captures/known publications, even without
meters; the graph wire schema is unchanged. Stable public-ID prefixes are now
shown consistently, with the run ID retained in the card tooltip.

Found a concrete missing-name invalidation: storing device metadata did not
notify ba_gossip_view subscribers. It now does, after storage; unchanged facts
still produce no update. This fixes that stale-view cause, without inventing
another name cache or changing discovery.

CLI read both phones at 22:37:21: each had three neighbours including the
temporary Inspector (two without it). XR logs show ThinkPad failures at
22:37:07, :10, :13 and :17; mini at :09. Both had received remote credentials and
eight candidates but remained checking with zero received data. Mini metadata
path events at 22:36:48 and :53 correctly logged reconnect=false. Continued
connection attempts are verified; the installed phone snapshots did not expose
the owner's search timer. New session.neighbour_search reports real searching,
backoff/waiting/idle phase, target/count and pending contacts in Inspect state.
Unit checks prove below-target completion arms a retry and that retry restarts
search. Search policy is unchanged. Inspector removed again after capture.

Focused Erlang tests (including metadata invalidation, monitor rendering and
search lifecycle), 16 JS tests, syntax checks, core compilation and Web asset
assembly pass. Existing stale layout-test canvas sizes were enlarged for the
larger interactive cards. App builds/installation and manual graph interaction
checks remain for the owner. ThinkPad root cause remains open; Mac success after
about a minute is owner-observed and must be compared with the failing phones.

## On-demand ICE diagnosis and Windows logging — 2026-12-08

Inspect state can now collect bounded ExICE public check/data stats outside the
path owner, with candidate type/family counts and up to four working pair
summaries. No addresses, credentials or workers are exposed, and no graph polling
was added. ExICE 0.16.1 recreates local candidate IDs and omits per-pair packet
counts in its public stats; those misleading fields are deliberately excluded.
A fresh Inspector reached ThinkPad's public IPv4 NAT candidate and exchanged
data within roughly seven seconds of the first observation. Other advertised
routes failing is normal for Internet peers and does not prove school filtering.

ThinkPad answers existing capabilities, while the new state read timed out and
log read returned unavailable. Found the standalone Windows/Web entry point
never installed retained file logging; it now calls the common file logger
before starting the Device. Core and Web compile; Windows execution and new
phone/Windows ICE summaries await rebuilt apps.

## ThinkPad setup after Mac restart — 2026-12-08

Fresh Mac diagnostics at 22:17:12, 22:17:24 and 22:18:01 show ThinkPad paths
expiring with ICE state connected, neighbour=false, received=0, three local
candidates and eight remote candidates, both credential-readiness flags true.
Thus candidate exchange occurred and ICE sometimes reported connected, but
the path did not complete neighbour acceptance before the deadline. At 22:18:15
a later path failed after becoming an accepted neighbour and receiving 187
datagrams. This explains delay through setup/retry cycles, but does not yet
separate data-path failure from a neighbour-acceptance/restart race. Do not
attribute the remaining ThinkPad issue solely to NAT or the iPhone reset bug.

## VS Code terminal commands — 2026-12-08

Added the missing parent-workspace `.vscode/settings.json`: integrated terminal
PATH includes the core's aliases directory on macOS, Linux and Windows (Git
Bash). Wrappers already resolve their repositories from their own locations,
so changing the terminal's current directory does not affect command discovery.
Existing terminals need reopening to inherit the new PATH.
Verified command discovery in login zsh from the parent, product and nested test
folders, and `build --help` from `/tmp`. Existing personal shell aliases remain
unchanged. Windows/Linux settings are supplied but not executed here.

## Core-only build — 2026-12-08

Workspace/product `build --core` now delegates to the existing host core build,
skipping apps, product UI and iOS runtime preparation. The workspace alias works
without the product checkout. Core builds include CLI default settings and local
Reception on Linux as well as macOS/Windows; native audio remains macOS/Windows
only. Regression still performs no build; missing-build errors point to
`./build.sh --core`. This is a smaller build target, not a new incremental native
compiler: the existing audio engine script still recompiles sources.
Verified the full `build --core` workspace-alias path on macOS, including native
engine compilation/signing and successful completion without an app/iOS build.
Shell syntax and regression-script Python syntax checks pass. Windows/Linux
execution remains unverified; no regression run was started.

## Bare CLI commands — 2026-12-08

`kill` now defaults to all locally managed Devices, with optional `device`,
`--all` and `--devicename` selectors. Bare `list` selects a reachable local CLI,
Monitor, AVOIN or other managed Device instead of requiring a running CLI
observer. It skips stale endpoints and prints an empty result if none run.
Existing Session-wide listing and JSON formats are reused.
Two focused CLI tests and Erlang compilation pass. Empty-home command smoke
checks passed for bare kill/list; no user Devices were killed during validation.
Bare list also completed against the live PCS gathering through the existing
Inspector, without a Device selector.

## iPhone reset policy and CLI diagnostics — 2026-12-08

Downloaded the iPhone's full runtime log through its existing signed Inspect
log reads, without Xcode/USB. Its Dec 8 log contains 100 network-change
notifications by 21:36, including identical visible properties and repeated
Wi-Fi/cellular fallback changes. Every notification reset all direct paths and
Reception. Fresh log-tail inspection confirms the same behaviour at 21:46.
These are real connection resets, explaining the empty/returning neighbour
list; NWPath metadata does not establish that traffic switched to cellular.

Source now distinguishes address, usable interface, status and IP-family changes
from cost/description/fallback changes. The latter preserve working connections;
ordinary ICE liveness checks still detect paths that fail. Swift captures local
interface addresses at each event, rather than trying to reconstruct the old
address after it changed, and suppresses identical path descriptions. The log
records whether each event caused reconnection.

Fresh five-second collection still has five responders. iPhone and ThinkPad each
have three neighbours, excluding each other; the two Macs and Inspector have
four. UI rows deliberately show accepted local neighbours, so the phone's absent
ThinkPad row agrees with the actual graph. ThinkPad setup failures continue even
between reset bursts: a separate NAT/ICE reachability problem remains possible.
The ThinkPad's remote log read returned unavailable; its side is not yet verified.

CLI `inspect device --state` now returns only the target's bounded, consented
neighbour/discovery state, local Device rows, direct-path state, exclusions,
clock and receiver state. Saved invitations/settings are excluded; replies use
the existing addressed read protocol. `inspect logs --tail N` downloads a bounded
recent byte range with existing rotation and approval checks. Direct-path failure
logs now include local/remote candidate counts and credential-readiness flags,
without credentials or candidate addresses. Own-Inspector state and a 32,000-byte
iPhone log-tail download were verified live. Shared Swift package compilation
passes; the iOS host file parses. Erlang compilation and 22 focused tests pass
(reset policy, Inspect approval/bounds, CLI parsing, read deadlines and direct
path lifecycle). The consent/direct-path fixtures now start their required graph
owner, fixing stale fixtures from the earlier graph change. Source changes are
not installed on user devices; the
phone fix and target state reads remain unverified in a rebuilt phone app.

## iPhone neighbour follow-up — 2026-12-08

The iPhone subsequently answered fresh collections and bounded log inspection.
Its report has Mac, Mac Web and the temporary CLI observer as neighbours; neither
it nor ThinkPad reports a neighbour link to the other. The iPhone's retained
log explicitly shows ThinkPad path failures and setup deadlines through 21:29:47.
This is actual path establishment failure, not solely UI list rendering.

At 21:28:44 the iPhone's NWPathMonitor report changed from Wi-Fi to Wi-Fi plus
cellular fallback and expensive=true. That triggered all direct paths and
Reception to reconnect. At 21:28:46 another notification with no visible property
change triggered reconnection again, followed by another description change.
Earlier records show the same pattern around 19:02. These reports do not prove
that all audio used cellular; they establish repeated reset triggers while
Wi-Fi remained listed. Whether reset policy or ICE/network reachability is the
underlying ThinkPad failure remains to investigate. No runtime policy changed.

## Live neighbour/Device-list investigation — 2026-12-08

Fresh five-second CLI collection of PCS found Mac, Mac Web and ThinkPad, plus
the temporary audio-disabled CLI observer. All desktop pairs reported direct
neighbours in both directions. The only reported audio stream was ThinkPad to
Mac. The known iPhone creator identity did not answer an addressed inspection
and was absent from collected reports/responders; phone playback reported by
the owner cannot be verified from these desktop-side observations.

Native Mac logs record Ethernet to Wi-Fi at 21:18:59 local time, another path
notification at 21:19:01, and the Web neighbour failing at 21:19:11 with setup
deadline at 21:19:33. Desktop links had recovered by collection. Both Mac and
Web logs also show repeated failures to the known iPhone identity up to 19:05.
This establishes real neighbour-path disruption, not only a UI drawing issue;
iPhone-side background/network/signalling state remains unverified. Native
media and Erlang signalling use separate transports, so audio can continue
without healthy neighbour discovery or UI updates. No app/runtime was restarted
or changed; only the temporary observer was added for read-only inspection.

## Off-air capture ownership race — 2026-12-08

The retained session-load-z6apba24 logs show that joined and playing passed;
off-air failed when ba_audio_worker attempted capture:start during stopping.
Capture exited with shutdown/owner_down: its catch-all DOWN clause interpreted
late monitors from removed media peers as owner death. This supplies a concrete
cause for the previously unexplained off-air error, unrelated to graph building
or clock synchronization in this run.

Capture now retains monitor references by role, accepts only the current
owner/engine/source/peer reference, and demonitor-flushes them on stop. Clearing
capture also abandons an outstanding native start response. Reconciliation
cannot restart a capture while its off command is pending. The regression's
fallback kill returns a JSON list; the step parser now handles that without
trying to read object fields, preserving its result and continuing diagnostics.

Validation: 14 focused EUnit checks and 10 Python checks pass, covering stale
peer/source events after confirmed stop, actual owner events, pending-stop
restart suppression, existing job lifecycle and list-shaped cleanup replies.
Logs remain in runtime-logs and the retained runtime home. No Devices started
or stopped, no native build/deployment, and no new regression run.

## Local graph as an incremental Device mirror — 2026-12-08

Removed the whole-snapshot builder and the local graph's sampling timer.
Publications patch their own connection fields while retaining other sections;
unrelated publications do not touch the connection copy. Requested snapshots
are stored copies, with no operational-owner reads or recalculation. Publisher
replacement/death clears its fields and namespace separation remains intact.
Clock owners publish changed readings; the gossip owner publishes its counters
and relay observations in one-second batches. Native counters keep their existing
push cadence. This adds no periodic network traffic or new remote cache.

Validation: 63 focused EUnit checks and default compilation pass, covering field
isolation, unchanged copies, owner replacement/death, schema, counters, clocks
and publication behaviour. The three-Device integration passes independent
collectors, transport-counter coverage, no retained replies and departed-Device
removal. It caught an initial-counter gap: gossip now publishes its baseline
immediately, then batches subsequent updates. A broad receive in the meter test now
selects its own response, avoiding unrelated mailbox messages. No native build,
large regression, deployment or retained-Device changes.

## Audio temporary-job ownership — 2026-12-08

Audio command jobs and mute confirmation now use linked, monitored work in the
original Device scope. Mute results return through the original audio worker;
only its known monitor can settle a job. Normal shutdown cancels and waits for
all tracked jobs before releasing audio resources. Abnormal owner death also
ends jobs through links, including hard kill when terminate cannot execute.
The audio observer's diagnostic job now follows the same ownership rule.
A shared scoped spawn_link_monitor helper uses OTP links/monitors directly.
This does not roll back commands already accepted by another process.

The local-graph review confirms an implementation mismatch: published sections
mirror Device state, but updates and a periodic timer rebuild a derived graph
snapshot. The intended graph is the Device's structured state mirror, from
which requested copies are provided. No graph implementation, audio-routing,
Reception fallback or module-boundary changes were made in this batch.

Validation: 15 focused EUnit checks pass, covering normal/crash/hard-kill job lifetime,
scope inheritance, mute success/failure/late results, observer shutdown/results,
and existing command/publication behaviour. No native build, regression,
deployment or live Device changes.

## Native null output for tests — 2026-12-07

The existing Linux lab output timer is now a shared native NullOutput adapter.
Port engines on macOS/Windows/Linux accept --output null; Erlang selects it
with audio_output => null (standalone option output => null). It renders stereo
48 kHz blocks every 10 ms and discards samples without opening OS audio output.
Transport, decryption, FLAC decoding, buffering, resampling, mixing and meters
still run normally. Session-load uses this by default; the scheduling/routing
measurement script also defaults to null, with --audible selecting hardware.
The engine hello identifies the adapter; Erlang rejects old binaries that do
not confirm null output before starting any speakers/captures.

Validation: macOS native rebuild and Erlang compile pass; two ownership EUnit
checks and nine Python checks pass. The focused two-engine ICE/SRTP tone check
passes decoded packet counts, nonzero output levels and output stop/restart,
using confirmed null adapters. No broad regression, product deployment or
Windows/Linux target build; null rendering does not measure physical latency.

## 64-Device clock failure and audio cleanup — 2026-12-07

The supplied session-load-o9s3agg5 run passes playback for every listener but
fails the time-server check: 24 of 65 Devices have zero SNTP readings and a
last-read timeout, retaining their usable system-clock mapping. Saved runtime
logs show no crash reports. The test started local SNTP but set only
BA_TEST_SNTP_PORT, which the integration probe understands and the public CLI
does not. CLI Devices therefore still queried the public default server.
A generated per-run settings file now selects the local server through the
normal clock_reference setting; production clock behaviour is unchanged.

The regression's failed-graph branch skipped off-air. This is corrected:
finally attempts off-air after any audio-phase outcome, including exceptions;
if it cannot confirm the stop, the test tears down just the publisher and its
children. Logs and other Devices/services remain available until the next run.

Validation: nine focused Python checks pass, covering failed checks, failed
enable/stop, exceptions, success and local clock configuration. Erlang file:consult
confirms the generated settings contain the chosen local port and tone source.
No regression was rerun and no running Devices were stopped during this fix.

## Intermittent 16-Device playback investigation — 2026-12-07

The supplied failures report all 17 clocks synchronized; failed listeners have
no native counters or startup measurement, pointing before playback timing.
One reproduction showed the same missing listener and off-air worker error.
A receiver race was found: automation was notified before its changed section
was published, allowing its first read to miss an offer. Both ordinary changes
and reconciliation now publish before notifying. A deterministic test suspends
the graph writer and verifies automation cannot wake before publication.

CLI runtime logging now uses the existing dedicated file handler, surviving
Elixir Logger startup. Regression results retain runtime logs; the 16-Device
fixture now cleans its own previous Devices/services/state before the next run,
leaving current Devices, Reception and SNTP available afterwards. The initial
preserve-publisher-on-failure behaviour is superseded by mandatory off-air above.

Validation: 21 focused EUnit checks and default compilation pass. One 16-Device
run after the ordering fix passes joined, playback, off-air and silence; three
additional on/off transitions pass. The original off-air worker exit reason
remains unproven because its old logs were empty; no clock change was made.
Current test runtimes remain available, off air. No deployment.

## One local graph per Device — 2026-12-07

`ba_local_graph` now owns all published sections in one protected ETS table,
replacing the individual owner tables. Existing publication/subscription APIs
use this storage. Session namespaces remain separate within the one Device
process. Publishers are monitored: death clears their sections and a replaced
publisher cannot overwrite or remove its successor's values. Graph failure
restarts dependent publishers through the root's existing rest_for_one order.

The local connection snapshot is maintained on publication/invalidation, with
one-second local refreshes for transport counts, clock readings and meter ages.
Monitor collection reads this ready snapshot and still collects remote reports
fresh for each request. No remote graph cache or periodic network traffic is
introduced; operational transport/clock tables retain their owners.

Validation: 86 focused EUnit checks pass, covering namespace isolation, ready
reads without owner calls, owner death/replacement, subscriptions, standalone
engine events and Device recovery after graph failure. Default compilation and
the three-Device local Monitor integration pass (two collectors, transport
counts, no retained answers, departed Device absent). No 128-Device performance
run, native/product build or deployment.

## Addressed Monitor replies and traffic counts — 2026-12-07

Collection requests still flood; graph/name replies return only to the requester
along the request's first-arrival route. Replies are never retained or broadcast.
The existing bounded request record owns the return route; a broken route means
a missing report this round, with a fresh request needed to retry.

Graphs and Monitor frames now expose cumulative gossip-envelope sent/received
counts, bytes, send errors and a restart timestamp per Device. Graph totals
include their reporting-Device count. Forwarding, duplicates and rejected
received envelopes count; ICE/STUN and native media do not. Sends count transport
handoffs, not delivery acknowledgements; asynchronous snapshots omit their own
subsequent reply sends. Optional session-load/regress-test flags
`--max-gossip-sent` and `--max-gossip-received` assert caps after graph steps,
requiring complete counter coverage. No arbitrary default cap is imposed.

Validation: 74 focused EUnit checks and three Python checks pass; default-profile
compilation and a disposable three-Device integration pass, covering two
independent collectors, transport counts, no retained replies and departed-Device
absence. The 128-Device CPU effect has not been remeasured. All participating
runtimes need this collection schema; no product/native build or deployment was
performed. Bans are unchanged.

## 128-Device startup CPU investigation — 2026-12-07

The owner's run (session-load-9cmr9ht3) started 128 Devices plus a Monitor in
12.6 s. Audio is disabled by default above 100 Devices; saved graphs show zero
streams. The joined check took two collections; settled made 12 in 62.742 s.
Its final graph has all 129 reports, converged neighbours and one direct group
(406 links). Only clock checks failed: 84 Devices report time-server timeouts.

CPU spikes recur roughly every five seconds during settled, matching repeated
fresh graph collections. Each collection separately requests names and graph
blocks; their replies were then river-flooded to all Devices. Assuming one graph
block per responder and the final topology throughout, 256 answers/round can
cause about 175k link sends, or about 2.1M over 12 rounds. These are topology
estimates, not recorded transport counters; earlier rounds/topology vary.
Each envelope is decrypted/decoded; each new record verifies its signature and
join certificate. Exact retained duplicates reuse record verification but still
need envelope processing. Existing gossip trace counts deduplicate accepted
records and do not measure all sends/duplicates. Memory compression also reached
about 10.5 GiB with pressure warning. No CPU profile was captured during that
finished run, so crypto/serialization/GC/OS costs are not apportioned.

These observations motivated the addressed replies above. A new run is needed
to separate remaining observer work from quiet-peer load and attribute CPU costs.

## Temporary local-work ownership — 2026-12-07

The Device's tab/router now owns request, restore, close and start jobs through
one linked/monitored path. Normal shutdown cancels and waits for pending work;
crashes end it by links. Results are applied only by the original owner through
known monitor references, and closed scopes reject late results. Restore/tree
operations retain original owner/supervisor PIDs instead of targeting replacements.
This adds no independent Session entity or new lifecycle framework.

Validation: 23 focused EUnit checks pass, covering owner normal stop/hard kill,
job failure, stale results, closing scopes, cancelled tree starts and existing
recovery/consent/view/join behaviour. Compiled in the test profile; no full
regression, product build, native rebuild or deployment was performed. These
checks do not promise rollback of commands already accepted by another owner.

## Registry and process-group recovery — 2026-12-07

The Device root now restarts dependants in order when Registry/pg owners fail.
A small Registry partition watcher also detects registration loss beneath a
surviving Registry supervisor and waits out orphaned partitions after a hard
kill. Session trees and their coordinator share one_for_all supervision; their
dynamic tree owner is replaced and ephemeral bindings cleared before restoring
saved IDs. Identity/settings remain outside that group. External view streams
monitor/rejoin the publication scope and resume pushed updates.

Validation: nine focused EUnit checks pass, including five injected failures
(Registry supervisor, Registry partition, permission pg, publication pg and
Session coordinator), existing consent/view tests, old-owner stop, clean tree
restoration, stale tokens, fresh permission-group membership and post-recovery
view delivery. A disposable macOS native check passed for all four Registry/pg
faults: old owner/port/OS process stopped and a restored Session started a fresh
engine. Native binary was reused; no microphone, playback or external Session
was used. This does not prove active audio/hardware-buffer draining or iOS/
Windows recovery. No product build/deployment or full regression was run.
Evidence: /tmp/ba-device-recovery-tests.log and
/tmp/ba-native-recovery-check.log. Temporary work ownership is fixed above.

## Standalone engine statistics ownership fixed — 2026-12-07

Standalone engines no longer open the Session's named statistics table. Their
connection snapshots go to their existing explicit owner as ordinary engine
events. The normal Session engine still owns/publishes its scoped ETS view.
No shared publication abstraction or new global registration was added.

Validation: six focused EUnit checks pass (standalone snapshot delivery,
Session statistics publication and existing published-state tests). The core
compiles. The existing two-native-engine loopback ICE regression passes,
connecting in 503 ms despite incomplete STUN gathering; both standalone engines
start concurrently without the ETS collision. No physical audio, full regression,
platform packaging or deployment was performed. Registry/pg and Session helper
ownership findings remain open for the next incremental change.

The owner clarified that Ban is valid live-gossip state checked by peers during
join; Kick is requested Leave, allowing rejoin unless banned. Corrected the docs
that had treated Ban itself as contrary to the design. Source still marks the
ban topic `remember => true` and saves the author's record through ba_gossip_store;
that retention discrepancy is recorded separately, with no Ban behaviour change.

This is the current summary, not the historical work log. Full prior notes,
including validation limits and unselected proposals, are in
[old stuff](old-stuff/2026-12-07/PROGRESS.md). Current design is
[design](DESIGN.md); next work is [PLAN](PLAN.md).

## Documentation and leftover cleanup — 2026-12-07

Archived the accumulated roadmap/history, completed messaging/layout migrations,
speculative future architectures and obsolete consent/backend descriptions.
Shortened architecture, plan, layout, terminology, names and Session policy.
Replaced the obsolete Reception Session/chat description with its actual opaque
transport boundary. Removed retained-Monitor timing claims and stale source links.
The owner confirmed the working directory layout; workspace guidance now matches it.
Archived obsolete product release/catalogue notes and the old Opus/adaptive-
playback build handoff; current release verification stays explicitly incomplete.

Removed the old map-shaped open_sessions adapter; the current writer and reader
use Session-ID binaries. This does not change identities, invitation format,
privilege migration or running Devices. The changed ba_sessions module compiles
with warnings as errors. An isolated init check verified that current IDs
restore while obsolete map entries are ignored, using only in-memory fixtures.
No application deployment or full regression was run.

The [OTP ownership report](OTP_OWNERSHIP.md) covers Registry/pg restart dependency
problems, standalone-engine ETS ownership and asynchronous Session helpers.
Isolated tests reproduced the named ETS collision and a trapping registrant
surviving Registry restart without a registration. Whole-runtime fault recovery
and native shutdown were not exercised; no ownership fix is claimed.

## Recent implemented work awaiting broader validation

- Monitor/graph refreshes collect fresh bounded reports, without retained
  monitor_report history. CLI graph output and regression checks share the graph.
- Neighbour reconnects release active slots and have a setup deadline. Live
  iPhone/Azure validation remains distinct from unit/integration checks.
- Network-change diagnostics explain recorded old/new paths. They did not
  narrow the restart policy; equal logged fields do not prove equal routes.
- Azure supports max-per-VM placement, post-count list/status and CPU/load
  reporting. New resource sampling needs an updated lab release on VMs.
- One shared local resource sampler covers runner suites and direct regression
  runs. Console samples are compact; full readings stay in logs. Thirteen focused
  checks passed before this documentation cleanup; a macOS sampling check ran.
  Linux/Windows resource paths and full application regression were not re-run.

## Design/code gaps

Ban is distinct from Kick and belongs in live gossip. Its author's current
disk retention differs from the clarified design; no Ban or stored privilege
conversion was changed during documentation cleanup or the engine fix.
Hardware timing, uninterrupted playback across the whole test interval and
cross-platform failure recovery are not proven by a graph snapshot or a compile.

## iOS complete-engine extension prototype and setting name — 2026-12-12

Implemented the owner's approved opt-in host experiment. The same complete
native engine is linked into the app and broadcast extension; the iOS build
produces two static libraries sharing the identical core objects and libraries.
Only the platform shell differs. The extension feeds converted ReplayKit audio
directly into the native engine, with no PCM crossing the app/control boundary.
Default `BA_BROADCAST_ENGINE = 0` preserves the legacy ring path; setting 1 in
AVOIN's shared iOS Xcode config selects the extension host while broadcasting
and app host otherwise. Ordinary app playback does not request a broadcast.

`ba_audio_engine_transport` separates framed control transport from engine
commands, replies and events. Extension discovery uses an atomically replaced,
short-lived App Group endpoint plus a random 256-bit capability in the initial
hello. Native command history and Erlang crash-state formatting redact the
capability. Authentication has a five-second read timeout and a bounded frame;
a valid controller has no read timeout during suspension. Host identity is
available through native hello/status (`ios-app` / `ios-broadcast`), including
the existing `audio_streams` Device API.

The native bridge waits for OTP's host-refresh acknowledgement before enabling
capture. The audio worker serializes refresh with capture reconciliation, so
queued input notifications cannot restart capture on the old host during the
transition. Refresh stops captures and terminates the old supervised controller;
receiver intents retry and the audio worker reconciles captures. Stopping an
already failed capture now clears its error, allowing replacement-host startup.
The app rechecks host state after foregrounding, and the extension withdraws its
endpoint before posting the stopped notification. Broadcast status rejects stale
heartbeats after an extension crash.

This is a prototype with stream restarts and possible audible gaps, not seamless
buffer/ICE migration. Control socket closure deliberately resets native streams
and may finish the broadcast. Retaining/recovering a detached controller is not
implemented. App suspension still pauses OTP negotiation, policy/clock refresh
and commands. Long-lived control backpressure, extension memory headroom,
hardware speaker output in the extension and physical capture continuity need
on-device qualification. No iPhone install/launch or live Session alteration was
performed for this change. The earlier PCM copy-order fix is preserved.

The runtime setting is now exactly `'secondary-switch-fraction'`, default `0.2`,
with inclusive range 0–1. Both Erlang and native command validation accept zero;
existing packet-cadence/jitter, playback-budget and history guards remain in
place. The integration fixture writes the renamed key. The diagnostic field
`arrival.recovery_fraction` and native command protocol retain their names.
Custom config files using the old `audio_recovery_fraction` key need updating;
there is no UI control or compatibility alias.

Validation: focused Erlang endpoint/ownership/capture/settings checks passed;
native control component check passed authentication rejection, correct-token
hello, reconnect, host identity, 0/0.2/1 acceptance and out-of-range rejection.
Native SRTP/arrival checks passed, including zero/full-response fraction bounds.
Both iOS arm64 libraries compiled and linked; an unsigned iPhone app with its
embedded extension built successfully with the option enabled. Runtime preparation
also passed its packaged-call/dependency checks (90 core modules, 0 unresolved
imports; 18 applications, 0 missing dependencies). No broad/system regression or
physical-device playback/capture test was run. Final checks: 21 focused EUnit tests passed; the enabled unsigned app bundle
contains the newly packaged transport and host-transition code.

## Ten-Device stream interruption sweep — 2026-12-12

Added `beamaudio monitor --streams`: collect the existing Session graph and
print flat JSON rows (`provider`, `receiver`, `ssrc`) for open links, including
backups. Duplicate ICE attempts for the same pair/stream are collapsed. It can
collect through an existing Device, so the ten-Device test needs no extra
observer. The owner-local `interrupt_audio` API accepts a provider ID to select
an input and optional `wait:true` to return native drop measurements after the
window. Default primary-only behavior is unchanged. The engine executes the
timed RTP drop; the waiting API job carries no audio and does not block the
native control/audio threads.

`python3 tests/Audio/control/audio-backup-integration.py --stream-sweep` starts one
sender and nine listeners through the public CLI, fixes Response time at 200 ms,
checks baseline arrival cadence, takes the monitor stream list and requests
60 ms interruptions one at a time with no cooldown. The list is a snapshot;
inputs already closed by routing are skipped. At least one real packet drop
is required. Final assertions cover all nine listeners: unchanged stream ID,
advancing packet/render-run counters, unchanged 200 ms budget and no additional
missing frames, late packets or playback jumps. This is a registered runner
variant; no route or provider choices are forced by the test.

Initial runs exposed a real monitor bug: native `rate`, `frames`, `delay_ms` and
incident fields had been copied into graph audio rows, while graph validation
accepted only its declared bounded counters. Remote audio graph reports were
therefore rejected and the collecting Device saw only its own endpoints. The
outgoing projection now uses the same counter field lists as the validator;
native diagnostics remain available through their existing APIs and trace.
A focused test reproduces this with real published native-style counters and
round-trips the resulting graph report. Stream projection and graph checks:
19 EUnit tests passed. CLI/native macOS build and Python syntax checks passed.

Final requested run passed. Artifacts:
`builds/test-artifacts/audio-backup-0pomnrie/stream-sweep.json` plus the CLI
responses in that folder. There were 18 listed links, 17 completed 60 ms native
drop windows and one closed link skipped. Nine windows dropped traffic (195
RTP packets including retransmissions); the other eight inputs were idle during
their window. All nine listeners retained the same stream and 200 ms delay,
advanced their native continuous-render runs by about 6.3 seconds and had zero
additional missing frames, late packets or playback jumps. Test-owned Devices,
Reception and SNTP server were shut down afterwards. Earlier failing artifacts
remain under `audio-backup-m9na11ox`, `audio-backup-0lzazn_k` and
`audio-backup-a62q24wn` for the monitor mismatch/closed-list-link findings.

Limits: sequential CLI requests introduce overhead between the exact 60 ms
native drop windows; this is not a gap-free native fault schedule. Native null
output exercises decode/mix/render without physical speakers. No broad suite,
remote-network or physical-device checks, app build/deployment or commits were
performed for this change.

## Opt-in Device runtime measurements — 2026-12-12

Implemented the owner's simplified volatile measurement design. The Device
creates `ba_measurements` only after an approved start request; it owns the run
metadata and timestamped rows in ETS. A separate linked/monitored sampler reads
selected Device state at a configurable interval (default 250 ms), anchored to
monotonic time and skipping missed beats. Stop joins the sampler and keeps the
recorder idle for reads. New runs preserve earlier results. There is no default
activation, storage on disk, retention/aggregation service or health verdict.
Device exit destroys the table/results. No other Device/app is restarted.

Every row uses one format: sequence, name, value, UTC microseconds, monotonic
microseconds and Session scope. `ba_measurements:record/2` accepts named
JSON-compatible metadata/results from Device code and is a cheap no-op when
stopped or never started. Initial periodic sources are audio, clock, network
and runtime; the source module is separate from the generic recorder. Audio
reads existing cached native send/receive summaries, callback counts and cache
age, without ensuring/starting the engine or touching hardware. Missing audio
state is unavailable. Sampling faster than native reports repeats cached data
with its original observation time/age. It does not claim higher-resolution
native measurements.

Existing gossip handoff counters now optionally emit network.send and
network.receive records (peer ID and envelope byte count only). These observations
include forwards/duplicates and received envelopes before validation; sends are
accepted handoffs, not proof of delivery. They exclude content and native RTP.
Existing audio incidents optionally enter the same recorder as audio.incident.
Audio payloads remain wholly native. This change adds no waveform recorder or
calibration algorithm/action. Future calibration can write results or native
recording references into the same free-form record values.

Start/stop/status/read/record use the existing Inspect approval decision. The
recorder joins the Inspect permission group; revocation stops/joins its sampler
and blocks subsequent reads. Reapproval does not resume a run. Capture/playback
permissions are unchanged. The public Device API method is measurements with
action start, stop, status, read or record; it is available to CLI/native hosts.
No remote Session control protocol or new UI was added.

`beamaudio measure` has --start, --stop, --read, --record, --interval and --sources;
without an action it returns status. Reads select a run and sequence cursor,
returning records, next and eof (100 rows by default, up to 250 per reply).
No rows are evicted or summarized: requested recording consumes runtime memory
until Device exit. Usage and source semantics are in the CLI README.

Validation: rebar3 compile passed; 50 focused EUnit checks across measurements,
audio trace, gossip and CLI passed. Final lifecycle unit checks also passed
following the disabled-path lookup optimization. A real two-Device public-CLI
integration check passed approval refusal, opt-in sampling without any engine,
actual send/receive metadata, arbitrary custom values, periodic source fields,
ordered pagination, frozen results after stop, new-run retention and empty data
after killing/restarting the Device. The final CLI check also covers Unicode
custom values. The test is registered automatically by the repository runner.
No broad regression, native/app build, physical-device calibration or deployment
was performed for this change.

## Response time: Fast, Safe and a 10 s limit (2026-12-13)

The Response time setting now has Fast and Safe (Automatic with half and double the safety
margin), and fixed 150 ms, 3 s and 10 s (AVOIN's choices; Automatic itself, 350 ms and 5 s
are gone from the UI; the API and CLI still take `automatic`). The owner settled on Fast at
250 ms on a local Wi-Fi Session. The limit rose from 5 s to 10 s.

- `response_setting` carries a `margin` (50 or 200 per cent for Fast and Safe; absent means 100,
  so Automatic and fixed records keep the older shape that earlier builds accept).
  Fast and Safe are Automatic with half and double its safety margin; Fast may go down to
  50 ms and Safe not below 200 ms (plain Automatic keeps 400 ms). Selecting any of them starts the usual
  fresh calibration at 1,500 ms. The `offset` request takes `fast`, `automatic`, `safe` or ms.
- The native engine's `MaxResponseMs` is now 10,000 (ring buffer and delay histogram follow).
  An engine built before this change refuses more than 5 s, and its speaker stops, so
  Devices must be rebuilt together before anyone selects 10 s.
- Checks: 381 EUnit tests, dependency check, 67 web tests and the Chromium test pass. The
  automatic-calibration integration test now also checks Fast settling at 50 ms, Safe at 200 ms
  and a fixed 10 s reaching every listener's native engine (run with an engine rebuilt from source).

## Test levels and large Sessions (2026-12-28)

`testall`, `regress-test` and `measure-test` together run every registered test of both
repositories ([levels](BUILDING.md#test-levels)). The ten slowest tests moved to `regress-test`.
Four scripts that no command ran are registered now, and a unit test finds any new one.

Only Swarm tests can share a VM: Devices there have no audio, consent or measurements. Ban, chat
lines, shared VM and the Session load do. CLI, privilege and assistant tests need separate VMs.

`regress-test 128 40` failed because the graph asked every Device for its name, each time through
the whole Session, and two callers made each other's answers be dropped and asked again. The name
now travels in the Device report as `device_name`, and `ba_device_facts` keeps answers for 60 s.
Messages by the end of that run fell from about 150,000 to 37,000.
The CLI's reply limit cut graphs off above about 220 Devices; it is now 16 MB for them.

256 Devices failed now and then because the shared VM logged at debug level: it starts Devices
without `swarm_device_sup:start/1`, which sets the level. Every ICE check formatted a line nobody
read, and up to 1,370 processes waited for `code_server`. Both ways now call
`swarm_device_sup:configure_logger/0`. Joining 256 Devices takes 23 s instead of 53 s.

- Checks: 757 core and 44 AVOIN EUnit tests. The load passes at 128 Devices (40 s a step), 256
  (60 s, three of three) and 512 (90 s, one run). The failure at 256 was seen once, so its absence
  is likely, not proven.
- 1000 Devices pass every step at 180 s, two of two. They join in about 190 s. The gossip queue now
  takes 16 messages every 5 ms instead of 4. At 4 the Monitor dropped 9,887 messages and 10,658
  expired, and 496 of 1001 Devices reported.
- Limits: these Devices are silent and share one VM on one Mac. Playing audio on many Devices and
  real networks are not covered.

## CLI command forms (2026-12-28)

`set` is the one form for changes: `set responsetime 90ms`, `set mic enable`, `set on-air`,
`set config KEY VALUE`. `leave` takes a link, an ID or `all`. `--device` is short for
`--devicename`. The help has Session and Calibrate sections. Earlier spellings still work.
Checked with the CLI unit tests and `cli-session-integration`, which leaves Sessions by ID, by
link and all at once.

## Two settings files (2026-12-28)

An app's defaults are `system.device.config`. A Device's own settings are `user.device.config` in
its state folder; a Device moves its earlier `device.config` there when it starts. Output delays
moved from a file per Session to `output_delays` in it, still by Session and output, because a
delay is relative to the Devices measured with it. Building the Mac app no longer replaces the
Device's saved settings: the app carries the defaults, as on the other platforms.
AVOIN and BEAM Audio need builds from the same day, because the name of the defaults changed.
App packages were not built with this change.

## Speaker and microphone lists (2026-12-28)

`beamaudio speaker` and `beamaudio microphone` list every channel in the Session in one form. Each
Device answers the new `endpoints` read for its own hardware (`ba_audio_endpoints`); asking all
Devices is shared with the Session report. The engine now also reports microphones, volume and the
delay the OS states. Checked on this Mac with two silent Devices and with unit tests. The iPhone
adapter passed a syntax check only; the Windows adapter was not compiled. A Device needs this build
to answer. No measured values were seen live, because no round was run.

## Speaker history (2026-12-28)

A Device keeps the last 10 calibration values of each speaker in `user.device.config`, and the
speaker list shows them. It starts with the next round. Bluetooth speakers get a `speaker_id` that
matches between Macs and iPhones. Checked with unit tests; no real round or Bluetooth speaker yet.

## Measuring apart from applying (2026-12-28)

`measure output_sync` runs a round that changes no delay, `apply` makes its members use the result,
and `measure clock_sync` lists each Device's own clock error. Every Device in a measuring round
needs this build; older ones are left out. Checked with unit tests, the CLI Session test and
simulated calibration rounds with AVOIN's solver. Not tried with real speakers.

## Solfeggio run, and measuring over music (2026-12-28)

`solfeggio` (applies at once) and `measure output_sync` (changes nothing) play a 1 s rising run of
solfeggio notes joined by glides over the music, 0.3 s apart (Bluetooth 1.5 s). Only a microphone on
air pauses while the runs sound. Every Device in such a round needs this build. `calibrate` still
silences the Devices, plays the 4 s sweep and applies, also together with older builds.
Checked: a simulated echoing room with eight speakers, up to music 10 dB louder (every arrival within
0.5 ms), the native measurement test, simulated rounds with AVOIN's solver, and
a live test (now AVOIN's `measure-over-music-integration.py`), where a listener's music had no gap during a round. Not
tried with real speakers, and the iPhone, Android and Windows engines were not built.
The simulated sound card now uses the synth's clock, so streams from the synth play in it.

## Calibration rounds moved to AVOIN (2026-12-28)

Starting and planning rounds, working out delays and the commands `solfeggio`, `measure output_sync`
and `apply` are AVOIN's. BEAM Audio keeps the sounds, playing in a neighbour's round, local
`calibrate`, the record formats, the delay in force and `measure clock_sync`. The solver
contract (`ba_calibration_provider`) is gone: an application brings the whole
[controller](protocols/calibration.md#session-controller) instead. Checked with both unit suites and the
simulated live tests. No app package was built and no real round was run.

Fixed on the way: a listener's route that changed just as a Device went off air crashed its capture
and the audio worker with it (`ba_audio_capture`).

## Calibration faults found with real speakers (2026-12-28)

- **No microphone, no correction:** an iPhone whose microphone was not allowed played in every round,
  and the others heard its Bluetooth speaker about 282 ms late, but it never used their readings. Now
  it does, also when only one other Device listened. One that takes no part keeps its delay.
- **Groups that did not hear each other:** the offset between them is a guess (about 10 ms off in the
  real rounds). The delay is still applied; Chat now says so. Not solved: a better guess.
- **Solfeggio** rises in the first half of a round and falls in the second. Alternating every slot
  (briefly committed) hid runs from each other: 77% of arrivals right in a simulated room, against
  99% or more for both all rising and two halves.

Checked with both unit suites, the native test, the simulated live rounds and the real rounds'
readings run through the new solver. Not tried with real speakers.

## Calibration in a real Session, second evening (2026-12-28)

- **Sweeps silence everyone who hears of the round**, also a Device that refuses, fails or was not
  ready. Up to 30 s before the plan, then until the plan ends. Streams go on underneath.
- **macOS permission dialog:** a round waited for its answer without a limit, and the audio engine with it.
  Now 2 s; the Device then plays without its microphone.
- **A split round keeps earlier delays.** Over music two groups did not hear each other, and the guess
  between them replaced the delays of a complete sweep round (4.9 to 22.2 ms, 41.5 to 80.7 ms).
- **One answer per round:** a delay is worked out when every member has reported, or after 15 s.
- **Round commands are all in AVOIN.** Chat `/calibrate` was still in the core after the split, and
  `/solfeggio` was first added next to it. Both are now AVOIN's (`ba_calibration_chat`, through the
  existing `chat_commands`). The instructions had never said that features belong there; now they do.

Checked with unit tests, simulated live rounds, and both real rounds run through the new rules. The
permission dialog itself was not tried. Open: over music, a Device hears little beside its own speaker.

## `beamaudio /ai` (2026-12-28)

The assistant's shared code moved here from AVOIN, to [`src/Apps/assistant/`](../src/Apps/assistant/README.md):
providers, the tools a Device offers a model, login storage, and the command. `beamaudio /ai` and
`avoin /ai` are the same command with the same saved login. AVOIN keeps `/ai` in Chat, its settings,
and the name shown at sign-in (`assistant_name`). BEAM Audio's own web page still offers no assistant.

Checked with both unit suites, the live tool test, both commands and web routes against a running
Device while signed out, and the calls packaged for the Mac and iPhone runtimes. Not tried: a sign-in
or an answered question, Windows, Linux and Android packages, and the built apps.

## Prefixes name the layer (2026-12-28)

Modules, processes and tables in `src/Swarm/` are now all `swarm_`, and AVOIN's own are
`avoin_`; audio and apps stay `ba_` (DESIGN section 7.8). The gossip process module
`swarm_gossip` became `swarm_gossip_server`, and its API `ba_gossip` became `swarm_gossip`.
Older entries here use the old names. Saved files, messages between Devices, `BA_*` settings
and the application name `ba_device` did not change. Crash lines in Chat are now recognised by
their form instead of a `ba_` prefix, which also missed `swarm_` modules before.

Checked in a copy: both unit suites, live Session, CLI, audio, calibration and automatic
Response time tests, the AVOIN release, and that a rebuild over an old build leaves no old
modules. Not tried: the built apps, or old and new builds in one Session.

## Received audio outlives its connection (2026-12-28)

A media attempt that ends without the listener asking (ICE failure, setup timeout,
replacement, a lapsed publication) no longer stops its
speaker. The host keeps it for at most 11 s while the engine plays what it holds, and
a new attempt on the same capture joins the same buffer. A publisher going off air,
the listener's own stop, suspend, leaving, and withdrawn permissions are still immediate.

Checked: unit tests. Not tried: a phone, built apps or a real network switch.

## The VM owns the audio engine (2026-12-28)

`ba_audio_device` moved from each Device to the VM (`vm_children` in the application
environment). A Device started by a host also shows its name in apps now: the name
it was started with counts as a given name.

Checked: unit tests and the dependency check. Not tried: a real engine, two audible
Devices in one VM, a shared VM or built apps.

## Shared VM Devices play audio (2026-12-28)

Devices in a shared VM with `components/0` subscribe and play through the VM's one
engine. Three things had stopped them: the engine was launched without the Device's
output setting, a Device's process tree lost its Device below a supervisor that had
never looked it up, and the engine took only 16 contexts (now 1024). Output correction
is per context, so each Device keeps its own. A stream stops an ended attempt's speaker
through `ba_stream_payload`, not by calling `ba_speaker`; earlier entries reporting a
clean dependency check after the playing-out change were wrong about that one call.

Checked: unit tests, the dependency check, lab unit tests, and on a Mac with a real
engine and no sound device: 1, 16 and 40 shared Devices all played with no missing
frames. At 40 the engine took about 380 MiB and 0.7 cores, the Erlang VM 335 MiB and
0.7 cores. Not tried: Linux, Azure, a sound device, or output calibration.

## Web app for Devices in a shared VM (2026-12-29)

`ba_device_web_sup:listen(Device,Port)` serves one hosted Device; a host VM with no
Device of its own starts the service with `listen => false`. The view stream now
watches that Device's published state. The lab's shared VM uses it on port 8765+N.

Checked: web unit tests and, locally with three shared Devices, the page, a command,
live events and closing a stopped Device's port. Not tried: a browser, Linux or Azure.

## Reads follow a known route (2026-12-29)

A read of a Device that is no neighbour was flooded through the whole Session.
It now goes to one neighbour, the one that Device's last answer or shared record
came from, and each Device on the way does the same. Where no way is known, or
when the first try fails, it floods as before. See
[What a Swarm read costs](SWARM-ROUTING.md#known-routes-29-december-2026).
Unit tests and a local run of 24 Devices in one VM passed. Not tried on real
networks or in a large Session.

## Level history length is a setting (2026-12-29)

Linux killed the shared Erlang VM on Azure lab machines when memory ran out, after
3 to 7 hours with nine Devices each. The level history explains most of the growth:
about 4 readings a second and 311 bytes each, up to 96,000, so about 29 MB per Device
after seven hours. `level_history_hours` now limits it; the default is unchanged and
the Azure lab sets 1 (about 4.5 MB). A changed value applies after a restart.

Checked: unit tests, the dependency check, lab unit tests and that the launch flag
reaches the setting. Not tried: a long run on Azure. Not explained: one kill after
3 hours, and why Linux counts about twice the memory Erlang reports.

## Engine exits are reported once, and only when they are faults (2026-12-29)

Deleting the Azure lab filled Chat: every Device reported that its shared engine had
exited with status 143, which only means it was asked to stop. Such a stop is now a
debug entry. A crash of a shared engine is told once per VM and Session, with the
number of Devices it served there.

Checked: unit tests, the dependency check, and three Devices sharing one real engine
on a Mac: another Device's Chat got one report for a crash and none for a requested
stop. Not tried on Azure or Linux.

## A Session no longer splits when many Devices join at once (2026-12-29)

A few Devices starting together could fill each other's neighbour places and stop looking,
cut off from the rest. A Device with enough neighbours now also keeps one link to a random
contact from Reception (`swarm_outside_link.erl`); the graph's `search_status` shows it as
`outside`.

Checked: 845 unit tests, the dependency check, and 100 local Devices shrunk to 10 and
regrown: 20 of 20 rounds at 4 neighbours, where 2 of 7 failed before, and 4 of 4 at 7.
Reception gets about 70% more lookups per regrowth; gossip is about the same. Not tried on
real networks, Azure or 1,000 Devices. Details in
[SWARM-COMPARISON.md](SWARM-COMPARISON.md#the-fix-one-outside-link-2026-12-29).

## Rejoining several Sessions: a link setup no longer waits without a limit (2026-12-29)

Rejoining Sessions II and III took minutes on real Devices. The Mac's log shows one cause of
delay: another Device received its link setup, checks and data came back, but that Device's
written answer did not arrive within 12 s, five times in eight minutes, each time with a
relay server in use. An answer waited until gathering from STUN and TURN servers ended,
which has no limit. It now goes out after 4 s with the candidates found so far
(`swarm_link.erl`) and logs "Link setup goes out before gathering finished".

Not proven to be the cause: on this Mac gathering ends within 3 s even with silent servers.
If it happens again without that log line on the other Device, look at the answer's way
through Reception. Several Sessions as such are not the problem: three local Devices in
three overlapping Sessions left and rejoined in under 2 s each time.

Checked: 846 unit tests, the dependency check and that local run. Not tried on real networks.

## Bridges: a Broadcast crosses from one Session to another (2026-12-29)

A Device with `bridge` on passes Broadcasts on between all its Sessions, with its speaker on
or off. The broadcaster's `reach` (0 to 8, default 0) says how many Bridges it may cross.
Both apply at once: `beamaudio config set bridge true`, `config set reach 8`, or the Bridge
and Wider reach switches in AVOIN's settings. Design in
[PLAN.md](PLAN.md#bridges-between-sessions-for-100000-devices).

49 local Devices, 7 Sessions of 7 and one Session joining the first Device of each:

| | No Bridge | Broadcaster joins all 7 | Bridges |
|---|---:|---:|---:|
| Others who hear it | 12 of 48 | 48 | 48 |
| Until all play | 0.1 s | 0.3 s | 0.4 s |
| Erlang while on air, cores / MiB | 0.62 / 272 | 1.07 / 339 | 0.77 / 324 |
| Engine while on air, cores / MiB | 0.46 / 295 | 1.12 / 593 | 1.02 / 499 |

One run each, Response time 1500 ms, no packets missing or late.

A ring of 6 Sessions of 3 with 6 Bridges, speakers on and off: Reach 0 and 1 stop where they
should; with 8 everyone hears it, up to three crossings away. Switching a Bridge off, or its
leaving a Session, moves the listeners to the other way round; how long the gap is was not
measured. Off air silences all Sessions within 0.1 s.

Checked: 853 unit tests, AVOIN's 55, the page tests and the dependency check. Not tried: real
Devices or networks, Devices with an older version, a Bridge with weak upload.

## Overload with 431 Devices on Azure — 2026-12-29

- 431 lab Devices, 11 to 18 on each `Standard_B2ats_v2`, joined one Session. Within
  minutes Linux killed the Erlang VM on 23 of 31 VMs for lack of memory. The four VMs
  read had no processor time left, and 100 to 300 link setups timed out per VM and minute.
- The owner's Devices went silent and played again once the lab was deleted. The Mac's
  log showed audio going only to Azure Devices, none over the home network. So the
  overload is the likely cause; the build was the same before and after.
- Not known: what filled the memory (one link setup takes about 0.1 MB), and how much
  the size of the Session adds to each Device's work. 80 Devices, 5 per VM, ran for
  five hours on the previous release without a kill.
- Open: Devices retry failed links without slowing down enough, a restarted VM brings
  all its Devices back at once, and a source on the home network is not preferred.

## Neighbour health, step 1

Swarm now records direct protocol negotiation outcomes alongside existing
neighbour contact times. No extra packets, timers, policy changes or Audio
dependencies. Two focused EUnit tests passed, including signed selection and
refusal, timeout, invalid and late replies, bounded history and close.
Expiry and behaviour under load remain unverified. Negotiation can be rare,
so this alone cannot detect every stalled Device. Playback continuity under
impairment remains a later acceptance check.

## Overload protection, step 2

Swarm now measures its own gossip timer instead of Audio's low-priority
rating timer. Swarm and Audio share local admission evidence. The signal is
per Session, independent of remote ratings, neighbour policy and transport.
Focused EUnit checks covered refusal and recovery, existing neighbours,
transit reads and replies, listener admission, discovery and rating thresholds.
Simulated load only. Continuous playback under load, shared VM resource
exhaustion and the cause of the Azure memory failures remain unverified.

## Overload protection, step 3

Swarm gates repeated link setup per peer. Four focused EUnit tests passed
for jitter bounds, expiry, setup suppression, mobility and working link loss.
The AVOIN shared Azure launcher now attempts one missing Device per pass.
Shell and embedded Erlang syntax checked. Local replay of the launcher loop
with simulated starts and no sleeps gave 1, 2, 3, 1 when Device 1 failed.
No Azure deployment, live playback test or scale measurement. The local
shared CLI host has no automatic bulk restart loop and remains unchanged.

## Overload protection, step 4

Swarm limits incoming work by delivering neighbour. Sixteen focused EUnit
tests passed, including datagram refill and suppression, request isolation,
queue capacity and release, and existing relay and collection replies.
Of 900 queued reports from one sender, 800 were admitted and 100 dropped.
A second sender's report was processed. This was a queue test with simulated
traffic. It does not establish a bound on the link owner's own mailbox,
latency under a sustained flood, graph completeness at scale or uninterrupted
playback. No live Session or Azure run.

## Overload protection, step 5

Adaptive routed reads and audio provider selection passed 35 focused EUnit
checks including locality, busy ratings, repeated negotiation timeouts,
fallback and recovery, standby promotion and an inconclusive trial. These
checks used simulated events. No live playback, impairment, Azure or Iroh
comparison was run. Membership is unchanged. The effect of parallel audio
during trials on bandwidth and continuity still needs measurement.

## Architectural renewal, phase 1

Reviewed the control and audio paths at e42ac3dc, including the Device
boundary, current contracts, native evidence and AVOIN calibration entry
point. [Two overlays](OVERLAYS.md) compares Narada and later End System
Multicast with the control and proposes interfaces for review. The phase
order is recorded in [PLAN](PLAN.md#architectural-renewal). Documentation
only. No runtime, application, protocol or test changes. No build, playback
test, deployment or new performance measurement.

## Phase 2a — peer observations and selection

Extracted local peer sampling and pure, stable ranking. Read fallback and
Audio provider selection consume the same observations. No changes to wire
messages, sampling traffic, thresholds or membership. Eight focused EUnit
tests passed covering frozen membership with fresh readings, ties, refusal,
timeout and recovery, routed reads, provider order and standby trials.
No live or scale run. Route and availability observation ages remain unknown.

## Phase 2b — evidence decay and freshness

Timeout streaks decay on demand. The scoring rule uses a 30-second half-life
and a 1.5 threshold. Availability and locality now have independent local
timestamps and 30- and 60-second preference windows respectively. No extra
traffic. A continuously busy peer may be retried when its unchanged report
ages out. Local admission remains in force.

Core compiled and 12 focused EUnit tests passed, including simulated ages,
reply recovery, duplicate ratings, route observations, read fallback and
provider ordering. These initial thresholds have not been tuned against
live playback, sustained overload or a large swarm.

## Overload tolerance with audio playing — 2026-12-29

16 local Devices, one VM and audio engine each, loopback links, silent output, neighbour
target 4, Response time 1500 ms, one broadcaster. One run of each.

- **Baseline, 30 s:** no missing audio.
- **4 Devices slowed for 45 s** (processes stopped 0.7 s of every second): the other 11
  listeners missed nothing. Listeners changed the playing provider 70 times.
- **The same 4 stopped for 30 s:** two listeners whose two providers were both stopped
  missed 7.6 s and 9.3 s, one missed 1.6 s, and eight missed 32 ms. **So the goal of no
  gap is not met.** The two swapped between their silent providers about every 2 s and
  had a new one only after about 8.5 s. Probably only loss of the link replaces a
  provider; not confirmed.
- **2 Devices flooding chat for 30 s** (4047 messages of 1.5 kB): no listener missed
  audio and every read was answered.

Not tried: a Device that is busy rather than stopped, other floods than chat, separate
computers, real networks, a larger Session.

## A listener with both sources stuck — 2026-12-29

The 8.5 s came from two things. A route switched to was judged only after 2 s of silence,
so two stuck providers were swapped back and forth until a link was declared lost. And
the next source was picked from earlier feed confirmations, which could name a Device
that was stuck too. Now a switch is checked after 300 ms, and if nothing arrives the
listener forgets those confirmations and asks its other neighbours again.

The same 16-Device test, one run, two freeze rounds of 4 Devices each, chosen so that
3 to 5 listeners had every source frozen:

- **First round:** worst gap 0.5 s (about 0.6 s of audio for each of seven listeners).
- **Second round:** worst gap 2.5 s, eight listeners missed 0.3 to 2.1 s. Not examined.
- **Slowed and flooded rounds:** no missing audio, as before.

The goal of no gap is still not met. 868 unit tests and the dependency check pass. Not
tried: real Devices or networks, a Device that is busy rather than stopped.

## Largest live Session, Azure in two subscriptions — 2026-12-29

The owner's observations while playing music, with home Devices and lab Devices:

- About 230 Devices worked: joining, leaving, on air again and calibration.
- At about 330 music still played on all of them. Later there were gaps and Devices
  out of sync or silent, setting changes took 30 s or more to arrive, and status
  reads covered 80 of 353 Devices. Automatic response time fell to 200 ms, which did
  not play; a fixed time did. A Device joining over mobile data never played.
- Removing the lab Devices brought back playback on the home Devices. Gossip was
  down to a few messages a second afterwards; response time read 3000 ms.
- The page's Device list could stay stale until touched.

Saved reports, counters summed over Devices since each joined:

| Listed Devices | Flooded addressed copies | Routed | Devices that dropped gossip |
| --- | --- | --- | --- |
| 141 | 3.2 GB | 6 MB | 3 (5 messages) |
| 237 | 14.5 GB | 12 MB | 234 (175,026 messages) |

Flooded copies of addressed messages are by far the largest traffic, and the gossip
queues overflow long before 330.

Why so much is flooded, from reading the code (not measured separately):

- Only reads cross the whole Session, and monitor, list and the report issue them.
- A read unanswered for 2.5 s forgets its route and is flooded. A busy Device that
  answers late looks the same as a broken route, so overload causes more floods.
- So does a Device with no route, the origin or any on the way, and every Device that
  receives such a flooded copy floods it on, whatever route it knows itself.
- The counters do not say which of these caused a flood. The reports' own reads are
  part of what they measured.

Changed afterwards: the second try of a read goes through another neighbour, and
floods are counted by cause ([routing notes](SWARM-ROUTING.md#known-routes-29-december-2026)).
868 unit tests and the dependency check pass. Not measured with many Devices yet;
the next large run shows it in the report's `gossip_kinds`.

Also changed: `report --ui` reads a little from every Device before more from any
(80 of 353 had answered). 39 report tests pass; not timed against a large Session.

The connection graph page rests after each read, twice as long as a slow one took,
and keeps unchanged cards; an artificial 400-Device graph drew in the desktop browser
pane. The screen feed to a window now rests as long as its last view took to build.
Lost subscriptions were ruled out as the cause of a stale Device list.

### The retry change measured locally — no gain at 40 Devices

40 silent Devices on one Mac, Reports collected with `beamaudio report`, flooded
copies counted per round. Three runs of each, old and new code alternating.

| Copies flooded during the reports | Old | New |
| --- | --- | --- |
| All healthy | 21, 242, 280 | 0, 351, 79 |
| 8 Devices frozen | 11685, 9211, 9270 | 9184, 9517, 11446 |

The averages with 8 frozen are the same. The new counters show why: the floods now
come from relays with no way to the target (`dead_end`, about 45 a run, about 200
copies each), which replace the floods the retries used to make. Healthy Devices
flood almost nothing either way. Not measured: how many reads were answered, or a
larger Session.

### Routed reads at a dead end

A stranded relay now tries one connected neighbour and keeps the read routed.
The origin's fallback and the return path are unchanged. All 85 gossip server
EUnit tests passed, including healthy neighbour preference, loop suppression
and keeping the guessed hop out of learned routes. Report coverage, latency
and total traffic under failures remain unmeasured with this change.

### One detour at a dead end — 40 local Devices

Three alternating runs each of 15d541f1 and 22ed3aed on one Mac. Same compiled
runtime with only swarm_gossip_send recompiled from each revision. Fresh local
Reception, clock and CLI home per run, loopback ICE, session-load.config
(neighbour target four), Monitor plus 39 silent Devices in separate VMs.
After a graph showed all 40, run one default beamaudio report via the Monitor,
suspend Devices 4, 9, 14, 19, 24, 29, 34 and 39 with SIGSTOP, repeat, resume
and shut down. Topologies varied. No audio or Azure.

| Measure | Healthy before | Healthy after | Eight frozen before | Eight frozen after |
| --- | ---: | ---: | ---: | ---: |
| Completed reads across three runs | 356/360 | 360/360 | 288/288 | 281/288 |
| Devices with all three reads across runs | 116/120 | 120/120 | 96/96 | 91/96 |
| Successful read p50 / p95 (ms) | 235 / 285 | 241 / 296 | 225 / 269 | 228 / 292 |
| Mean full report (s) | 20.63 | 16.57 | 71.76 | 82.57 |
| Mean gossip sent (decimal MB) | 4.77 | 4.70 | 5.68 | 1.88 |
| Mean gossip sends | 9,284 | 8,998 | 12,129 | 4,658 |
| Mean flooded / routed copies | 6,213 / 93 | 6,156 / 87 | 8,444 / 150 | 210 / 557 |
| Flooded plus routed copies per completed read | 53.1 | 52.0 | 89.5 | 8.2 |

Every unfrozen Device answered at least once each run. Count one read for
each error-free levels, streams or joins export per unfrozen Device including
the Monitor. Latency pools successful CLI collection durations, including CLI
startup. Whole report time includes failures and frozen targets. Before the
change the frozen reports discovered 38, 39 and 40 targets, afterwards 40 each.
That unequal timeout workload limits the time comparison. The only pair with
all 40 targeted took 78.80 and 80.76 s. Graph counter deltas bracketing each
report cover all unfrozen Devices, including background gossip and graph
traffic. These are transport counters, not total network interface bytes.

With eight frozen, gossip bytes fell 67% and copies per success fell 91%.
Successful reads by run were 96, 96, 96 before and 90, 95, 96 after. This is
a coverage risk, with too few runs to isolate its cause. Successful reads did
not get faster. The first healthy report had 30–31 no_route events at the
origin in every run, unlike the earlier low-flood baseline. Do not combine
those experiments. Compare first and repeat reports with a fixed target list
and trace missed reads before changing the fallback again.

### Learning routes from collection replies

The seven missing reads above had no individual traces. In a repeat we traced
one healthy streams timeout. The last relay on the first attempt received the
read, but the target never recorded it. The retry took seven detours and
returned to the requester. A graph reply had already crossed the network, but
only read answers and shared records taught Swarm routes. Collectors and relays
now learn the incoming hop from collection replies too. No extra messages,
timers or changes to the return path.

Same local 40-Device setup as above with a temporary report harness that kept
the initial roster even when a graph omitted Devices. Three fresh Sessions per
version. Each had a first healthy report and then one with eight frozen.
Two per version also had a second healthy report before the freeze. Counts
exclude reads to frozen targets, which still cost traffic and time.

| Round | Completed before / after | Mean flooded copies before / after | Mean gossip MB before / after | Mean report seconds before / after |
| --- | --- | --- | --- | --- |
| First healthy | 359 / 360 of 360 | 6062 / 0 | 4.98 / 1.92 | 25.15 / 17.68 |
| Repeat healthy | 240 / 240 of 240 | 105 / 0 | 1.71 / 1.98 | 18.45 / 18.12 |
| Eight frozen | 288 / 288 of 288 | 1686 / 177 | 2.80 / 1.99 | 81.08 / 79.94 |

The control (22ed3aed) also completed every responsive read under freeze.
The cause of the earlier seven misses remains unknown. First-report floods
disappeared in these trials. Warm traffic could rise. Topologies differed and
temporary per-hop file tracing penalises floods disproportionately, so timings
are diagnostic only. All 85 gossip server tests passed. No Azure or audio runs.

### T-Man ranking replay

Compared the existing contact queue with application preferences on identical
synthetic inputs. Helsinki and Tenerife chose different first probes. For
seven places the control kept two relays, four nearby contacts and a distant
one. The Audio declaration kept both relays and all five nearby contacts.
The warehouse declaration preferred a pickup-capable peer. Missing evidence
and ties preserved control order. Exclusions, cooldown and deadline checks
still applied.

All 12 neighbour replay and spare tests passed. This exercises pure decisions
in one VM with separate input views. No real Devices, position measurements,
exchange, admission changes or network performance comparison. See the
[fixture and assumptions](NEIGHBOURHOODS.md#running-the-offline-comparison).

### Runtime repair preferences and persistent Forget

The replay ranker now orders the existing two spare attempts on opt-in
repair. Forget and Avoid remain local to the Device and Swarm, separately
from ranking. AVOIN offers Allow under Forgotten Devices.

41 focused EUnit tests passed, including startup restoration, rejoining,
role allocation and degraded peers. A four-Device local shared-VM CLI test
exercised Forget, role edits, preference reset, isolation, Allow and subsequent
direct reconnection. Dependency check passed for 202 modules. AVOIN's 25
state tests and JS syntax check passed. No visual, hardware, audio, Azure or
scale tests. No evidence yet that ranked repair improves live performance.

### Three-way neighbour repair comparison

[All nine 100 → 10 → 100 local trials settled](SWARM-COMPARISON.md#repair-with-and-without-ranking).
No usable evidence on 82 candidate appearances during eight ranked repairs.
The first two choices always matched the same random input. Keep the default
unchanged. Counters are local totals without peer IDs. No Azure or playback test.

### Formation and optimization replay

The same ranker selected the initial three roots from synthetic distance
bands, retained branch quotas and left the fallback queue in control order.
A full-view replay protected two links and suggested a change only for
better evidence. All 18 focused replay and spare tests passed. Neither
decision runs live. Sticky labels remain a memory-only proposal.

## Recipient-specific repair recommendations

Opt-in ID ordering uses local observations and recent exchanges. Hints stay
local and expire after 60 seconds. Sticky labels remain separate. Dependency
check and 36 focused tests passed. [All 16 local Sessions settled](SWARM-COMPARISON.md#recipient-recommendations).
Choices changed without a clear speed advantage. No audio or WAN trial.

## Initial neighbour formation

Opt-in T-Man ordering of initial Reception contacts keeps repair independent.
[Four local 100-Device Sessions](SWARM-COMPARISON.md#initial-formation)
settled with no changes to cold join choices. Dependency check and 37 focused
tests passed. Supplied preferences tested in isolation only. No WAN or audio.

## Application proximity

[Eight local Sessions](SWARM-COMPARISON.md#application-proximity-at-join)
settled. In the two pairs with mutual membership measurements, proximity
improved locality. Join speed was inconsistent and often worse. Fixture
only, no runtime changes, real location data, playback or WAN test.

## One nearby root

[Three formation modes](SWARM-COMPARISON.md#one-nearby-root) used existing
role counts. All nine local Sessions settled and 13 focused tests passed.
One nearby root lost the locality advantage. No runtime change, physical
network or playback test.

## Ongoing neighbourhood observation

[One minute of local reads](SWARM-COMPARISON.md#ongoing-proximity-observations)
found 51 persistent suggestions among 60 Devices. No replacement mechanism
was enabled or added. Dependency check and 39 focused tests passed. Silent
loopback only, with simulated distances and no provider protection test.

## Reciprocal preferences

[Read-only capacity replay](SWARM-COMPARISON.md#reciprocal-preferences-and-capacity)
found one feasible bilateral improvement out of 51 after ten seconds.
Dependency check, 39 focused tests and synthetic replay checks passed.
One silent local Session only. No live requests or replacements.

## Second and third neighbour choices

[One read-only local trial](SWARM-COMPARISON.md#second-and-third-choices)
found four, six and seven disjoint pairs respectively after 30 seconds.
The dependency check, 40 focused EUnit tests and synthetic offline matching
checks passed. No changes to live formation, repair or links. No WAN, audio
or X-BOT test. See the [handover](HANDOVER.md).
