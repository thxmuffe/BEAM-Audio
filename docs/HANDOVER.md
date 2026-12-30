# Handover for Claude — Swarm neighbourhood optimization

Continue from BEAM-Audio on main. Read the workspace and repository AGENTS.md,
[PLAN](PLAN.md), [neighbour design](NEIGHBOURHOODS.md) and
[latest measurements](SWARM-COMPARISON.md#second-and-third-choices).
No AVOIN change is needed. The owner wants simple reusable Erlang components.
Realtime Torrent is the proposed framework for Swarms, Streams and Devices.
BEAM Audio supplies the audio engine. Session-wide inspection is optional.

Keep ordinary joining and repair as the control. T-Man-style ranking is
opt-in. In observation mode the Device proposes up to three locally known
alternatives to one distant neighbour. Only the diagnostic read computes
them. No swap protocol exists. The outside link is protected locally.
Audio provider protection has yet to be wired through a generic interface.

Reproduce from BEAM-Audio with the local CLI and Reception fixture built,
NetworkX available to Python for offline matching, and current core compiled.

```sh
rebar3 compile
python3 tests/Swarm/control/neighbour-comparison.py --choices --total 61 --target 7
```

The run saves `snapshots.jsonl` beside its results. Replay them again with
`python3 tests/Swarm/control/neighbour_swaps.py <snapshots.jsonl>`.

The [four-party swap results](SWARM-COMPARISON.md#four-party-swaps) are in.
The open decision is whether a Device may hold one temporary link above its
limit during a swap. If so, design the exchange next: messages, timeouts,
refusal, one swap per Device at a time, how d learns its distance to o, and
protection for links carrying audio. Keep matching and global checks in the
fixture. No central coordinator in Swarm. Do not start live replacements,
deploy or push without the owner asking.
