# The calibration round

How a group of neighbours measures every speaker with every microphone at
once, without a leader. Code:
[ba_session_calibration](../../src/audio/calibration/ba_session_calibration.erl).

## Who takes part

The Device where `/calibrate` is typed names the group: itself and its
connected neighbours, at most 8. Sweep commands go one hop. The saved spatial summary travels across the Session. Each member decides for itself, by its
calibration permissions. An observer, a Device already in a round, or one that
refuses still answers, with 0 outputs. Missing input or output hardware
also yields 0 outputs. Calibration set to No excludes the Device even
with automatic approval. Microphone set to No permits only playback of
approved sweeps. Other microphones can measure these outputs. Muting live
audio leaves the separate calibration permissions in effect.

## Steps

1. **Members.** The starter sends `calibrate:<round>` `{members}` to its
   neighbours.
2. **Stack entry.** Each member opens its permitted routes, then sends
   its entry: the Session time it is ready (`ready_ms`), its output count,
   which outputs are onboard (next to its own microphone) or Bluetooth, the
   reach of its speakers, and whether it switches route mid-round (iPhone:
   Bluetooth first, then its own speaker after a silent slot). A member that
   fails sends `{failed}` and counts itself out.
3. **Plan.** The first Device holding every member's entry derives the
   plan and sends it. The plan follows from the stack alone, so it is the same
   whoever sends it. The start is 3 s after the latest ready time. A silent
   member does not stop the round: after 8 s the starter plans it with those
   that have answered, starting 3 s from then, and says who was silent. Each
   later member waits 2 s longer, in case the starter is gone. A member that is
   ready after the plan fails the round and plays nothing. There is one
   mono output per 3.5 s slot, in stack order (ready time, then Device ID), up
   to 128 slots.
4. **Arm.** Each member checks that the start is 0.3 to 5 s away on its own
   clock, and repeats the plan to its own neighbours. That way, members that
   aren't each other's neighbours still hear it.
5. **Play and record.** At its slots each member plays a 4 s sweep. Each
   measuring member records the whole round. All times are Session time, the same clock
   the audio engines use.
6. **Analyse.** Each measuring member finds every slot's arrival in its own recording
   and sends `{detected, total, clipped, arrivals}`. A speaker-only member
   sends zero counts and an empty arrivals list. It keeps its previous
   local measurement. Two-way ranging requires recordings at both ends.
7. **Solve.** Every member uses the same arrivals, so each gets the same
   answer:
   - two Devices that both play onboard and record give their distance, with
     every latency cancelled;
   - each output's lateness and each microphone's delay follow from that;
   - a separate speaker (Bluetooth) is fitted from what every microphone heard.
     With too few microphones it is taken to be 2.5 m from the nearest one;
   - Devices on one computer whose sweeps come from the same separate speaker
     get one value, the mean: they play through it together.

   Each Device applies alignment in the measured Session only, and only its own,
   always from its latest round. A Device that heard nobody else keeps the
   correction it had: alone it cannot know its timing against the others.

| Who | Sends | To |
| --- | --- | --- |
| Starter | `{members}` | its neighbours |
| Each member | stack entry, or `{failed}` | its neighbours |
| First with a full stack, then every member as it arms | `{start_ms, stack}` | its neighbours |
| Each member | `{detected, …, arrivals}` or `{failed}` | its neighbours |
| Starter | `calibration_volume` `{round, volume}` | the whole Session, kept for an hour |
| Each member | `loudness` `{round, levels, volumes}` | the whole Session |

## Volume and loudness

- The starter asks every Device to use its own system volume. Each Device checks
  its calibration setting, moves its knob and tries again every 2 s until it is
  there. An iPhone can move it only while the app is in front; until then the
  request shows under the bell. Afterwards the knob is the user's; nothing puts
  the old volume back. A Device that joins within the hour follows it too, but is
  not told that it missed a round from before it joined. A muted starter asks for nothing.
- Each Device reports how loud its first reference microphone channel heard each
  output (mean of 500 Hz to 4 kHz) and its volume knobs as the sweeps played.
- A level is speaker loudness + microphone sensitivity. Several microphones
  separate the two, so it takes at least 3 Devices in different places. A
  microphone next to an onboard speaker is left out. Other distances are not
  corrected: a nearer speaker measures louder.
- The result (`loudness` in `calibration_results`, one Chat line per Device) is
  in dB against the middle Device. It changes no sound.

## A Device that was not measured

It keeps its correction from an earlier round, or has none, so it may play out
of sync. These are errors: red in Chat, in the monitor's gossip lines, and under
the bell of the Device itself.

- A member that fails says why (`{failed}`), at once.
- A Device with its speaker on that heard the round's volume request, but has
  neither a result nor a failure 30 s after another Device's `loudness`, says so
  under its own bell. A muted starter sends no volume request, so then only the
  others' Chat tells.
- Each member lists the playing Devices its round left out, in its own Chat.

## Rules

- No leader: any member may send the plan, and every copy is the same.
- Each member waits 20 s from opening its audio for the full stack. A member
  that hasn't answered by then fails the round, and the failure names it.
- Live `calibrate:<round>` records travel one hop and expire after 6 seconds.
- The [Session audio profile](../../src/audio/calibration/ba_session_audio.erl)
  holds this Device's measurements, what its neighbours heard in the same round,
  its alignment, role and optional XYZ position
  under the invitation's Session ID. The latest round always
  sets the timing. The map (where everything is) changes only when a round measured
  at least the Devices the map holds that are still in the Session, so a partial
  round never loses a place. A new map keeps the role and starts a fresh
  coordinate frame. Forget removes the local profile.
- The signed `spatial` promise is retained and repaired across the Session.
  It includes the map's round ID, role, position and one reference-microphone
  reading per detected mono output. Each reading uses a one-byte slot,
  signed 24-bit arrival in microseconds and one-byte SNR. Full local pairs
  and frequency response stay on the measuring Device.
- On rejoin the Device publishes its own contribution again. Space reads
  contributions for matching rounds and members. The first Device in the
  sweep schedule anchors the view. Missing measurements can lead to different
  estimates. Replaying a promise never triggers audio or changes timing.
