# The calibration round

How a group of neighbours measures every speaker with every microphone at
once, without a leader. Code, in [src/Audio/calibration](../../src/Audio/calibration):

| Module | Does |
|---|---|
| `ba_session_calibration` | one round: who takes part, the plan, recording and analysis |
| `ba_calibration_playback` | one round on a Device without a controller: plays, never records or plans |
| `ba_calibration_player` | what both kinds of round share: joining, opening the outputs, playing the sounds |
| `ba_calibration_records` | the record formats and who receives them |
| `ba_calibration_results` | between rounds: results, solving, loudness, who was missed |
| `ba_session_alignment` | the delay in force, saved in `user.device.config` (`output_delays`) |

## Session controller

The Session supervisor starts the module configured by the `ba_device`
application setting `calibration_controller` (currently `ba_calibration_results`).
Its `start_link/0` registers a gen_server under the Session-scoped name
`ba_calibration`. The client calls `{start,Self}`, `{place,Request}` or `results`.
Gossip casts `{record,Author,Round,Value}`, `{began,Round,Revision}` and
`{loudness,Round}` without waiting for the controller.

Set the module to `none` before opening a Session for playback only. An invited
Device still needs permission. It waits for a plan, plays its assigned sweeps
and publishes empty arrivals. It cannot initiate a round or change placement.
Local measurement and the applied delay remain readable. Its round runs in
`ba_calibration_playback`, which does not depend on the controller's modules.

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
   neighbours, for a round of sweeps. `sound: solfeggio` asks for the run
   instead, over the music; builds before 2026-12-28 refuse that record.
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
   mono output per slot, in stack order (ready time, then Device ID), up
   to 128 slots. Sweeps start 3.5 s apart. The next run starts 0.3 s later, 1.5 s
   after a Bluetooth output.
4. **Arm.** Each member checks that the start is 0.3 to 5 s away on its own
   clock, and repeats the plan to its own neighbours. That way, members that
   aren't each other's neighbours still hear it.
5. **Play and record.** At its slots each member plays a 4 s sweep, or the run: the
   solfeggio notes of four octaves from 500 Hz to 8 kHz, rising within 1 s, each held for half its
   turn and then sliding into the next. The runs overlap. They are all the same, and only
   the start tells them apart, so a speaker that is not Bluetooth must arrive
   within 0.25 s of its time: one later than that is missed or taken for the next. Each
   measuring member records the whole round. All times are Session time, the same clock
   the audio engines use.
6. **Analyse.** Each measuring member finds every slot's arrival in its own recording
   and sends `{detected, total, clipped, arrivals}`. A speaker-only member
   sends zero counts and an empty arrivals list. It keeps its previous
   local measurement. Two-way ranging requires recordings at both ends.
7. **Solve.** This step needs a [calibration provider](#calibration-provider).
   Without one the round ends with the measurements. Every member uses the same
   arrivals, so the same provider gives each the same answer. AVOIN's does this:
   - two Devices that both play onboard and record give their distance, with
     every latency cancelled;
   - each output's lateness and each microphone's delay follow from that;
   - a separate speaker (Bluetooth) is fitted from what every microphone heard.
     With too few microphones it is taken to be 2.5 m from the nearest one;
   - Devices on one computer whose sweeps come from the same separate speaker
     get one value, the mean: they play through it together.

   **A wrong clock is not a late speaker.** The sweeps play by each Device's own
   clock, but music follows its sender's. As a Device joins the round it notes how
   far the sender's clock is from its own, and its engine then keeps an even pace, with
   no gradual correction towards UTC, until the round ends. It subtracts that
   difference from its solved value. Of several Devices on air everyone uses the one with
   the lowest ID; with nobody on air, UTC as last read. If that sender's own clock is wrong, all
   corrections shift by the same amount, which a Device outside the round does not get. Nothing about it is sent, so
   a member on a build before 2026-12-25 still counts its clock error as lateness.
   Code: [ba_calibration_clock](../../src/Audio/calibration/ba_calibration_clock.erl).

   Each Device applies alignment in the measured Session only, and only its own,
   always from its latest round. A Device that heard nobody else keeps the
   correction it had: alone it cannot know its timing against the others.

| Who | Sends | To |
| --- | --- | --- |
| Starter | `{members}`, with `sound: solfeggio` for a round over the music, with `apply: false` for a round that only measures | its neighbours |
| Who applies, then every member that kept its result | `{apply: true}` | its neighbours |
| Each member | stack entry, or `{failed}` | its neighbours |
| First with a full stack, then every member as it arms | `{start_ms, stack}` | its neighbours |
| Each member | `{detected, …, arrivals}` or `{failed}` | its neighbours |
| Each Device with a speaker | `calibrates` | the whole Session, once |
| Starter | `calibration_volume` `{round, volume}`: the round's volume | the whole Session, kept for an hour |
| Each member | `loudness` `{round, levels, volumes}` | the whole Session |

### Measuring without applying

A solfeggio round plays over the music: the engine adds the runs to what each Device
plays, and streams go on. Only a microphone on air is silent, while the runs
sound: its listeners would play them again. The engine tells no level or
frequency response, since what arrived includes the music. A Device that
changes speakers within a round (iPhone) measures only the one playing.

An invitation with `apply: false` makes every member keep its result: the solved
delays go to the speaker's history, and the delay in force stays. A build before
2026-12-28 refuses that invitation, because it would apply the result.
`{apply: true}` on the round's topic makes a member that still holds that round as its
latest apply it, once, and repeat the record for its own neighbours. A Device with
calibration set to No ignores it.

## Calibration provider

BEAM Audio runs the round, asks for consent, measures, and checks, applies and
saves a correction. Working out the correction belongs to an optional process
that anyone can write. Code:
[ba_calibration_provider](../../src/Audio/calibration/ba_calibration_provider.erl).

- **Address:** an OTP process registered locally as `ba_calibration_provider`,
  one per Device. It belongs to its own application and supervisor, so its
  crashes never restart audio.
- **Start:** a release starts the application, or its name is in
  `BA_EXTENSIONS` with the application on the code path (for example `ERL_LIBS`).
- **Request:** the `gen_server` call `{calibration,1,Round}`. The number is the
  contract version. `Round` is a map: `round`, `device` (the measuring Device),
  `pairs` (what its microphone heard) and `peers` (`[#{device, pairs}]`, what the
  others heard). A pair has `slot`, `output_device`, `output_channel`, `onboard`,
  `bluetooth`, `arrival_ms` after the scheduled Session time and `ir_snr_db`.
  The Device's own pairs also have `detected`.
- **Answer:** `{ok,Offsets}` or `{error,Reason}`. `Offsets` maps a Device ID to
  how many ms its playback output is later than the median Device: a number, or
  `#{min, max, estimate}`. Leave out a Device that cannot be solved. It may also map a
  slot number to how late the output that played it is, against the same Device.
- **Outputs:** a Device keeps a correction for each output it played in the round: its own
  value for the first, the slots' values for the others. The one playing applies, and it
  changes with the output.
- **Limits:** the Device applies only its own values, within 500 ms, less its clock difference (step 7). It asks again
  as other members' readings arrive, and only the answer to the latest request
  counts. With no answer, the correction it had stays.
- **Several Sessions** can ask at once; answer each in its own process.
- **Trust:** a provider runs inside the Device's Erlang runtime with all its rights.

A Device without a provider still takes part, so the others can measure it. Set
its correction by hand with the Device API's `output_correction`, or in its Chat:
`/offset 5` plays 5 ms later than now, `/offset -5` earlier, on that Device only, until
the next round that gives it a correction.

## Volume and loudness

- Sweeps play like music: made at one level (-12 dBFS), then turned down by the
  Session's volume (`ba_session_volume`), which anyone's volume keys set. Each
  Device's own knob applies after that and is never moved. If there is
  none yet, the starter's own volume becomes it before the round. Builds before 2026-12-25 move their knob instead.
- Every Device with a speaker takes part. A round does not start when the volume is
  below 5 %; the starter is told why. A Device whose own knob is below 10 % takes
  part and warns in Chat that it may not be heard.
- A Device without a speaker (an Inspector, a null output, or any Linux Device today) sends nothing about
  calibration, and starters neither name it nor wait for it.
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
- A Device with its speaker on that heard the round begin (`calibration_volume`), but has
  neither a result nor a failure 30 s after another Device's `loudness`, says so
  under its own bell.
- Each member lists the playing Devices its round left out, in its own Chat.

## Rules

- No leader: any member may send the plan, and every copy is the same.
- Each member waits 20 s from opening its audio for the full stack. A member
  that hasn't answered by then fails the round, and the failure names it.
- Live `calibrate:<round>` records travel one hop and expire after 6 seconds.
- The [Session audio profile](../../src/Audio/calibration/ba_session_audio.erl)
  holds this Device's measurements, what its neighbours heard in the same round,
  role and optional XYZ position under the invitation's Session ID. The latest
  solved round sets the timing, which `ba_session_alignment` saves with its round. The map (where everything is) changes only when a round measured
  at least the Devices the map holds that are still in the Session, so a partial
  round never loses a place. A new map keeps the role and starts a fresh
  coordinate frame. Forget removes the local profile and the timing.
- The signed `spatial` promise is retained and repaired across the Session.
  It includes the map's round ID, role, position and one reference-microphone
  reading per detected mono output. Each reading uses a one-byte slot,
  signed 24-bit arrival in microseconds and one-byte SNR. Full local pairs
  and frequency response stay on the measuring Device.
- On rejoin the Device publishes its own contribution again. Space reads
  contributions for matching rounds and members. The first Device in the
  sweep schedule anchors the view. Missing measurements can lead to different
  estimates. Replaying a promise never triggers audio or changes timing.
