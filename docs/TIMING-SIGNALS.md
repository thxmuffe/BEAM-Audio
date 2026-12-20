# Timing signals

Which sounds to play, and listen for, to measure each speaker's timing:
in a calibration round, and while Devices are on air. Research notes,
2026-12-21. Nothing here is implemented yet beyond the sweeps a round uses.

## What a timing signal needs

- **Bandwidth.** Timing precision is roughly 1 / bandwidth: 5 kHz of
  bandwidth gives about 0.2 ms before averaging, plenty for sync (1 ms is
  34 cm of sound).
- **A sharp autocorrelation.** One clear peak when the recording is
  matched against the known signal, with low sidelobes, so reflections and
  other sounds do not shift it.
- **One signal per Device.** Rounds overlap sweeps. On air, several Devices
  may sound at once. Signals that barely correlate with each other
  (different sweep directions or codes) can be told apart.
- **Survives the path.** Bluetooth codecs (SBC, AAC) are lossy and often cut
  above 16-20 kHz, and phone microphones fall off up there. Small speakers
  distort loudly. Prefer roughly 300 Hz-12 kHz.
- **Short and quiet on air.** Tens of milliseconds, below the music.

## Gold standards (room measurement)

| Signal | Strengths | Weaknesses |
|---|---|---|
| Exponential sine sweep (Farina) | Best overall: separates distortion from the response, tolerates slight time variance, high signal to noise. What a round uses now. | Seconds long; audible. |
| Maximum length sequence (MLS) | High signal to noise, cheap to compute | Very sensitive to time variance and distortion (spurious peaks); periodic aliasing |
| Golay complementary pairs | Zero autocorrelation sidelobes when the pair is summed | Needs two plays, the same sensitivity to time variance as MLS |
| Time-stretched pulse / linear chirp | Simple, robust | Distortion folds into the response |
| Pink noise | Natural-sounding | Needs long averaging; no per-Device identity |

Farina's comparison found the sweep systematically better than MLS and
time-stretched pulses for electroacoustic measurements. Keep the sweep for
full rounds.

## While on air

- **Short audible chirps (recommended first).** A 20-50 ms sweep, for
  example 1-10 kHz, mixed in quietly at scheduled Session times. Same
  matched filter as the sweeps, Bluetooth-safe, cheap. Different sweep
  shapes per Device keep them apart. Phone acoustic ranging started this way
  (BeepBeep used audible 2-6 kHz chirps).
- **Near-ultrasonic chirps, 18-21 kHz.** Inaudible to most adults; used by
  phone ranging research (SonicPACT, a 2022 Sensors paper). Risky here:
  Bluetooth codecs and small speakers often cut that band.
- **Spread-spectrum watermark.** A pseudorandom code mixed in below the
  music's masking threshold; despreading the recording gives its arrival.
  Patents describe exactly this for syncing speakers, and Amazon has
  studied it over the air (reverb and offset make detection harder). Elegant
  and inaudible, but lossy codecs may remove what masking hides. Worth an
  experiment later.
- **Calibrating to broadcast** (PLAN item 7). No added sound: correlate the
  microphone against the stream being played (GCC-PHAT weighting sharpens
  the peaks in rooms). All speakers play the same signal, so this gives the
  spread between speakers but not which Device is which. Use it as a live
  sync-quality reading; bursts or a watermark say who to correct.

## Our own sounds

Every sound here is a chirp, a noise code or both, so each is also a good
measurement signal; they only sound designed.

- **Sonar ping.** A 30 ms rising chirp, 1-8 kHz, with a short metallic
  decay. Techy, clearly "measuring".
- **Birdsong.** Real birdsong is mostly frequency sweeps. Give each Device
  its own "species": rising, falling or arched sweeps of different pitch.
  The shapes barely correlate, so overlapping birds stay apart. Nature,
  and calming at low level.
- **Modem chatter.** Short up and down chirps that spell the Device's ID
  (chirp spread spectrum, as LoRa radios use). Each burst says who sent
  it and when, sounding like a data handshake.
- **Hi-hat groove.** Band-limited noise bursts from a per-Device code,
  placed on the beat. Inside techno it is just a hat pattern, and the
  noise is wideband, so timing is precise.
- **Raindrops.** Sparse falling-pitch droplets at code-chosen times,
  wideband in total; a different random seed per Device.
- **Start-up chord.** At the start of a round, each Device plays one note
  of a chord, each note a short gliding chirp in its own band: together a
  chord swell, separately one timing signal per Device.

## River (owner's idea)

A flowing river is noise with structure: a band-limited noise bed with slow
swells, plus bubbles. A bubble is a short sine whose pitch rises as it
decays (its resonance changes as it rises): a tiny chirp. Built from a
seed, the whole river is one long known signal, so a microphone finds it by
cross-correlation like any code.

- **Every Device at once, continuously.** Each Device's river comes from its
  own seed; different seeds barely correlate, so one microphone separates
  all rivers playing together. No turn-taking, unlike the round's slots.
- **Quiet.** Correlating a long stretch (about a second) gains a lot of
  signal over the music, so the river can sit well below it; and a quiet
  stream sound is easy to live with.
- **Precise.** The noise bed is wideband (keep it roughly 300 Hz-10 kHz and
  weight the correlation, PHAT, so its low end does not blur the peak); the
  bubbles add sharp chirp markers.
- **Not inside music** as a cover, unless it suits the set: it is its own
  sound. Good for a Session's idle or ambient state, or a dedicated
  "listening" moment.

## In our synth

The synth's samples come from [signals.h](../native/synth/signals.h), and the
analysis rebuilds the same samples and cross-correlates the recording with
them; so any new deterministic signal there is measurable at once, with no
new analysis (the sweep's impulse-response deconvolution stays for rounds).

| Signal | Effort in signals.h |
|---|---|
| Sonar ping, short chirps | Exists: `sweep` with a short length (falling sweeps need F1 > F2) |
| Birdsong, modem chatter, start-up chord | Small: a sequence of short sweeps per Device, like `tones` |
| Hi-hat, raindrops | Small: a seeded generator (noise bursts or decaying chirps at seeded times) |
| River | Medium: seeded noise, a band-pass and slow swell, plus seeded bubbles |
| Watermark under music | Not a synth signal: shaped to whatever is playing, in the engine |

## Recommendation

1. Rounds: keep the exponential sweep.
2. Bursts on air: short chirps in 1-10 kHz, quiet, a distinct shape per
   Device; start with "sonar ping" or "birdsong" and let the owner pick.
3. Add calibrating to broadcast as a passive sync-quality reading.
4. Later: try a spread-spectrum watermark, and check it survives Bluetooth.

## Sources

- [Farina 2008, sweep vs MLS](https://angelofarina.it/Public/Presentations/Farina-Ancona-2008_files/slide0145.htm)
- [Stan, Embrechts, Archambeau: comparison of methods (JAES 2002)](https://people.montefiore.uliege.be/stan/ArticleJAES.pdf)
- [Warren 2014: complementary sequences (UC San Diego)](https://escholarship.org/content/qt99n2978z/qt99n2978z.pdf)
- [Real room impulse response dataset (arXiv 1811.06795)](https://arxiv.org/pdf/1811.06795)
- [Over-the-air audio watermarking (arXiv 1903.08238)](https://arxiv.org/pdf/1903.08238)
- [Wireless audio synchronization using a spread code (US patent 10931909)](https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/10931909)
- [BeepBeep acoustic ranging](https://www.cs.purdue.edu/homes/chunyi/pubs/sensys106-beepbeep.pdf)
- [SonicPACT ultrasonic ranging](https://ar5iv.labs.arxiv.org/html/2012.04770)
- [Near-ultrasonic social distance detection (Sensors 2022)](https://doi.org/10.3390/s22197345)
