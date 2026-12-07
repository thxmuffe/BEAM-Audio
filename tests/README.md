# Integration checks

Checks that span runtime processes, apps or services live here. Component unit
tests stay beside their component: EUnit in `test/` (run
`rebar3 eunit` from the BEAM-Audio root), Swift tests in each package's `Tests/`, such as
OpenSound's OpenSoundKit.

## Run the registered tests

Run `python3 scripts/run-tests.py` from this repository, or open the sibling
OpenSound `Run Tests.command` (Mac) or `Run Tests.cmd` (Windows). One shared
catalog discovers EUnit projects, Swift test packages, Node test directories,
standalone Python tests and test escripts in both repositories; helper fixtures
and probes run only through the scenarios that use them. `--list` shows the
inventory without running anything; `--match TEXT` selects a subset. Use
`--match smoke` for quick build verification. Those are the automatic tests.
`--all` adds the regression level: the [Session load check](control/README.md#session-load-regression-level)
at 16, 100 and 1000 Devices. The 16- and 100-Device runs include the same
timed distributed-audio phase and require the native audio engine.

Tests run one after another and continue after a failure. The summary lists
every result and is saved to `builds/test-results/TIMESTAMP/summary.json`. Exit
status is 0 if all selected tests passed, 1 if any failed, and 2 if any were
unavailable: a different OS, a missing executable, packaged build or optional
dependency. The runner does not build native components; build them first. Run
`rebar3 compile` in the BEAM-Audio root before the control tests, so they load
current code. A subset never reports that all tests passed.

The runner uses one shared background resource sampler
(`control/machine_load.py`) for every suite that lasts long enough to sample.
Every second it writes a compact single-line host/process summary to the
console and full timestamped CPU/memory/RSS details to the suite log,
independently of test output or steps. Measurement caveats appear once;
idle helper processes are hidden from the console but retained in the log.
Short checks may finish before the first sample. The test process and its
descendants are selected by PID; unrelated applications are excluded from
process totals, while host readings describe the whole machine. Windows
currently reports host metrics only. Unavailable counters are reported
explicitly rather than replaced with zero. macOS and Linux include process
groups; summed RSS can count shared pages more than once. See the
[Session load guide](control/README.md#session-load-regression-level) for memory
definitions. Direct Session load runs reuse this sampler; other standalone
checks get sampling when launched through this runner.

| Directory | What it checks |
| --- | --- |
| `control/` | Sessions between disposable local Devices: Erlang probes and the public CLI ([details](control/README.md)) |
| `Reception/` | Local Reception fixture used by the control checks; packaged release boot |
| `transport/` | Native SRTP late-join regression (no audio or network) |
| `macOS/` | Audio engine measurement: one sender, two receivers on one Session clock, real output |
| `apple/` | One Device per Mac: a second running copy is refused |
| `Windows/` | Packaged Windows host and the shared web frontend against the real runtime |

None of these is a listening test. Speaker alignment, physical iPhone playback and
calibration stay manual until a measured test exists. Most checks use a local
Reception; `session-gossip-integration.py` uses the public one by default (`--url`
overrides it).
