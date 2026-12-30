# Calibration

A group of neighbours can measure every speaker with every microphone at once, without
a leader, and correct how late each one plays. BEAM Audio has the parts: a Device plays its
sounds in a round, records, analyses one recording, keeps a delay and applies it. Starting
rounds and working out the delays needs an application, such as AVOIN.

Code, in [src/Audio/calibration](../../src/Audio/calibration):

| Module | Does |
|---|---|
| `ba_calibration` | the Session's optional controller, or none |
| `ba_calibration_playback` | one round on a Device without a controller: plays, never records or plans |
| `ba_calibration_player` | what every kind of round shares: joining, opening the outputs, playing the sounds |
| `ba_calibration_records` | the record formats and who receives them |
| `ba_local_calibration` | `beamaudio calibrate`: this Device's own speakers and microphones |
| `ba_session_alignment` | the delay in force, saved in `user.device.config` (`output_delays`) |
| `ba_speaker_history` | the last 10 values of each speaker |

## Selecting players

`ba_calibration:participants/0` offers `/beamaudio/calibration/player` v1
to direct neighbours. Version 1 means the existing sweep and Solfeggio
invitation, plan and playback messages. A speaker can participate without
installing a controller. Consent and hardware checks still run at invitation.

After 500 ms, only unanswered neighbours with the older `calibrates` promise
are added to the selected players. Packet loss can look like an older peer.
An explicit zero excludes that Device even if it previously advertised support.
Older controllers still see the promise.

## Session controller

Without a controller a Device takes part when a neighbour invites it and its
permissions allow: it waits for a plan, plays its assigned sounds and publishes empty
arrivals, so that the others can measure it. It never opens the microphone and
corrects nothing. It has no command that starts a round.
A round of sweeps needs a quiet room, so every Device that hears of one is silent until it ends,
also one that refuses or fails.
Local measurement and the applied delay stay readable (`calibration_results`), and the
delay can be set by hand: `/offset 5` in its Chat plays 5 ms later than now.

An application (see [Building on BEAM Audio](../EXTENDING.md)) brings a controller with
`ba_calibration:install(Module)`. `Module:start_link/0` registers a gen_server with
`swarm_session_scope:registration(ba_calibration)`. The Session supervisor starts one in each
Session, last, so its restart stops no audio.

- **Calls** from the core: `results`, and `own_loudness` for the speaker list. The commands that
  start a round are the application's own: it adds them to the Device API (`device_apis`) and to Chat
  (`chat_commands`), and sends them with `ba_calibration:request/1`.
- **Casts** from checked gossip records, which never wait: `{record,Author,Round,Value}`,
  `{began,Round,Revision}` and `{loudness,Round}`.
- **Tools:** `ba_calibration_player` to take part and play, `ba_audio_engine:hold_clock/1` for an
  even clock during a round, `ba_session_alignment:set/2` to apply a delay and `measured/2` to
  only remember it.
- A controller runs inside the Device with all its rights. It must ask for the calibration
  permissions, as the player does.

## Records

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

The formats must not change without need: a Device rejects a record it does not know and does
not pass it on, so plain Devices must know all of them.

- Live `calibrate:<round>` records travel one hop and expire after 6 seconds.
- `members` names at most 8 Devices. `sound: solfeggio` asks for the short run over the music;
  builds before 2026-12-28 refuse that record, and `apply: false`.
- A stack entry is the Session time it is ready (`ready_ms`), its output count, which outputs are
  onboard or Bluetooth, the reach of its speakers, and whether it switches route mid-round.
- A plan gives each mono output a slot. Sweeps start 3.5 s apart; the next run starts 0.3 s
  later, 1.5 s after a Bluetooth output. The first half of
  the runs rises, and the rest falls. A rising and a falling run hide each other, so at least 1.5 s
  separates the two halves.
- The signed `spatial` promise is kept and repaired within the round's
  [group](../SWARM.md#group-delivery): `group` (the round's ID), role, position and one
  reading per detected output (one-byte slot, signed 24-bit arrival in microseconds,
  one-byte SNR). `loudness` goes the same way. Devices outside the round receive neither.
- Replaying a promise never triggers audio or changes timing.

## Sounds and volume

- The sweep takes 4 s, from 20 Hz to 20 kHz. The solfeggio run holds the notes of four octaves from
  500 Hz to 8 kHz, rising within 1 s, each sliding into the next. It is added to the music. What else
  that app plays fades 7 dB down over 1 s, 0.5 s before its first run, and back over 1 s, 0.5 s after
  its last. Only a microphone on
  air is silent while runs sound: its listeners would play them again.
- Both are made at one level (-12 dBFS), the solfeggio run then 7 dB lower, and turned down by the Session's volume
  (`ba_session_volume`). Each Device's own knob applies after that and is never moved.
- A Device without a speaker (an Inspector, a null output, or any Linux Device today) publishes no
  `calibrates` and is not named in rounds.
