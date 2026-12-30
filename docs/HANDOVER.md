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

Look at `swarm_tman:proposals/3`, `swarm_neighbourhoods:observe/2`,
`swarm_neighbour_policy:free_slots/1` and Python `fallback_choices`.
Only aggregate results are retained. The final four snapshots gave 4, 6,
7 greedy disjoint pairs through ranks one, two, three. Maximum matching
gave 4, 7, 7. Seven possible links involve 14 Devices. No evidence yet
that dropping the old links would help the whole Swarm.

Once the owner agrees, study X-BOT and replay
four-party swaps offline alongside the three-choice baseline on the same
fresh snapshots. Account for both displaced peers, capacity during setup,
outside links at either end, reciprocal benefit, connectivity and refusal.
Keep matching in the fixture. Avoid adding a central coordinator to Swarm.
Do not start live replacements, deploy or push as part of this comparison.
