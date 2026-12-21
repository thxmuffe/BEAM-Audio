# The calibration round

How a group of neighbours measures every speaker with every microphone at
once, without a leader. Code:
[ba_session_calibration](../../src/audio/calibration/ba_session_calibration.erl).

## Who takes part

The Device where `/calibrate` is typed names the group: itself and its
connected neighbours, at most 8. Records go one hop only, so rounds in other
neighbour groups never meet. Each member decides for itself, by its
calibration permissions. An observer, a Device already in a round, or one that
refuses still answers, with 0 outputs.

## Steps

1. **Members.** The starter sends `calibrate:<round>` `{members}` to its
   neighbours.
2. **Stack entry.** Each member opens its microphone and outputs, then sends
   its entry: the Session time it is ready (`ready_ms`), its output count,
   which outputs are onboard (next to its own microphone) or Bluetooth, the
   reach of its speakers, and whether it switches route mid-round (iPhone:
   Bluetooth first, then its own speaker after a silent slot). A member that
   fails sends `{failed}` and counts itself out.
3. **Plan.** The first Device holding every member's entry derives the
   plan and sends it. The plan follows from the stack alone, so it is the same
   whoever sends it. The start is 3 s after the latest ready time. There is one
   mono output per 3.5 s slot, in stack order (ready time, then Device ID), up
   to 128 slots.
4. **Arm.** Each member checks that the start is 0.3 to 5 s away on its own
   clock, and repeats the plan to its own neighbours. That way, members that
   aren't each other's neighbours still hear it.
5. **Play and record.** At its slots each member plays a 4 s sweep. Every
   member records the whole round. All times are Session time, the same clock
   the audio engines use.
6. **Analyse.** Each member finds every slot's arrival in its own recording
   and sends `{detected, total, clipped, arrivals}`.
7. **Solve.** Every member uses the same arrivals, so each gets the same
   answer:
   - two Devices that both play onboard and record give their distance, with
     every latency cancelled;
   - each output's lateness and each microphone's delay follow from that;
   - a separate speaker (Bluetooth) is fitted from what every microphone heard.

   Each Device applies its own output correction.

| Who | Sends | To |
| --- | --- | --- |
| Starter | `{members}` | its neighbours |
| Each member | stack entry, or `{failed}` | its neighbours |
| First with a full stack, then every member as it arms | `{start_ms, stack}` | its neighbours |
| Each member | `{detected, …, arrivals}` or `{failed}` | its neighbours |

## Rules

- No leader: any member may send the plan, and every copy is the same.
- Each member waits 20 s from opening its audio for the full stack. A member
  that hasn't answered by then fails the round, and the failure names it.
- Records live 6 s and travel one hop (`neighbour_once`).
- Results stay in memory. The CLI saves them only when asked.
