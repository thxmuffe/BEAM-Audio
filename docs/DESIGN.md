# BEAM Audio design

Current design and terminology. It replaces the former ARCHITECTURE, TERMINOLOGY and
SESSION_* documents, which are archived in `old-stuff/2026-12-09/`. Facts come from the current docs and source (2026-12-09); the last section lists what
still needs the owner's confirmation.

Naming decisions so far: no "Contract"; "gossip", not "river"; "right", not "privilege"
(the topics `privileges` and `privilege:` keep their code names until renamed); "inspect"
is what a Monitor does, not a second name for it; "device graph" for a Device's own
state; Session describes audio participation. [Swarm](SWARM.md) names the network in the new interface.

## 1. What it is

BEAM Audio is a network of Devices that play the same audio at the same time.
You join with a link and play. There is no configuration and no central server in the
audio path. Every Device can be a speaker, a source, a microphone or all three, and
the group calibrates itself.

## 2. Principles

### Values

1. **Playback first.** High quality and completeness come before low latency.
   Every sample that plays plays in sync, with no gaps. The delay needed for that is
   one shared, visible setting, the Response time.
2. **Promises, not commands.** A Device says what it will do and asks others to act.
   Nobody can order another Device. Rights are promises their holders keep.
3. **Self-governance.** A Device may always leave. No Device is irreplaceable. There is
   no master, no clock leader and no owner whose absence stops the group.
4. **Non-interference.** Messages are whispers. A Device may answer or ignore them.
   Asking never changes another Device's state by itself.
5. **Sharing by choice.** People join willingly and stay in control. Default settings
   automate the work, but the user decides what the Device may be used for, and
   nothing from outside overrides that.

### Design rules that follow

| Rule | In practice |
| --- | --- |
| Non-blocking and concurrent | Nothing waits for an answer. Prefer one-way messages over UDP. Queue or stash work instead of blocking. Slow work runs outside coordinating processes. |
| Distributed and scalable | Each Device knows itself for certain, trusts its neighbours, and treats everything else as gossip. Nobody relies on reaching every Device: not a Device, not Reception, not the Monitor. Silence means unknown, never gone. |
| Few obligations | A Device must keep to the Response time and sign its messages. Everything else is optional. |
| Cheap to run (long-term goal) | Low CPU, memory and battery. Reception only introduces Devices and holds no Session state. A TURN relay carries a stream only for a pair of Devices that cannot connect directly, and is not needed once they can. |
| One implementation per behaviour | Prefer existing OTP and library mechanisms. No speculative compatibility layers. |

## 3. How it works

**Joining, as it works today.** Holding the invitation link is the only admission.
1. **Read the link.** `beamaudio://s/<ticket>` holds the creator's key, a nonce, a 128-bit
   secret and up to four Reception addresses. The Session ID is derived from the creator's
   key and the nonce.
2. **Derive the keys.** From the secret the Device derives three things: an *invitation key*,
   with which it signs its own Device ID. That signed ID is its *join certificate*, and every
   record it writes carries it, so anyone can check that the author holds the link. An
   *envelope key* seals Session messages; Reception does not have it. And a *mailbox ID* is
   the name under which Devices meet at Reception.
3. **Connect to Reception.** The Device opens an authenticated WebSocket and registers its
   mailbox. Reception lists the Devices connected under that mailbox right now.
4. **Search for neighbours.** One Reception call names up to eight contacts. At the default
   target of seven, a new Device with at least three contacts probes three in parallel.
   Each root gets its own introduction ID. During the first second, each root and
   the first distinct callbacks from its branch can contribute 3, 2 and 2 candidates
   respectively. Then any branch may fill gaps. Spare contacts, repairs and smaller
   contact lists use sequential probes, about a second each.
   Each attempt is a setup exchange through Reception (introduction, then a callback with ICE
   details) that opens a direct path. A search lasts at most 20 s.
5. **Accept.** Over the new path the two Devices exchange a `neighbour` request and answer
   (`accepted` or `full`). A Device reserves a slot while its request is open.
6. **Learn the Session.** The new neighbours send the records still alive: the Session name,
   rights, publications and chat from the last hour. From then on the Device takes part in
   gossip. Reception carries no Session state.
7. **Keep going until there are 7 neighbours** (at most 14 by default). Below target it searches again,
   waiting 5 s, doubling to 60 s. A Device with no neighbour searches again at once.
   Settled Devices that lose a neighbour repair the same way.

Nobody knows the whole Session: a Device knows itself, its neighbours, and what gossip has
brought. There is no member list and no manager.

**Direction (proposed, not built): Reception only for joining.** Today a settled Device keeps its
Reception connection open and pinged, so Reception's load grows with the number of Devices. The
proposal, written up in [PROTOCOLS.md](PROTOCOLS.md#proposal-reception-only-for-joining-not-implemented), makes the load follow the rate of joins:
- A Device is connected to Reception only while joining or while below its neighbour target.
- Per Session, Reception lists the Devices connected right now (at most 200, newest first) and
  gives a joiner up to 8 of them at random. Setup then goes through those live connections, as
  today.
- Settled Devices check in briefly (about 30 s) at random times, so a joiner never finds an empty
  Session. The interval scales with the Session size seen in gossip, so 2 to 4 members are
  connected on average at any size. A check-in also renews TURN credentials.
- After joining, setup for further paths travels over neighbour links, and TURN covers paths
  that cannot connect directly.
- Many Reception instances can serve different Sessions with no shared state, chosen by the
  invitation or by a hash of the Session.
- Still open: the check-in length and target count, how an instance is chosen, and how long a
  joiner waits before reporting that no member could be reached.

**Gossip.** Devices make signed records and forward newer ones to their
neighbours, skipping the one they came from. Each Device keeps its own copy of the
records still alive. A record is either a *promise* (what a Device says about itself
or sets for the Session) or an *observation* (what a Device saw about another or the
Session). The topic of a record fixes its scope, route and lifetime. Routine state
follows changes; nothing polls the whole Session. Silence alone never means a Device
left.

Publishers send to every neighbour. Relays skip the incoming neighbour and
the original author. Playback control still goes out immediately. For Chat
and one-shot collection requests, relays send to two neighbours first,
then wait 21–40 ms before sending
the remaining copies. A duplicate cancels only the copy to the neighbour
that sent it. A neighbour that sends a retained record this Device already
holds is pruned for that author (`swarm_gossip_tree`): its later records reach
it as batched fingerprints (`announce`, every 250 ms), and it asks for any
that have not arrived within 750 ms (`want`, which also grafts the asker back
to full copies). A record that is not retained, or that is not always
forwarded, is never announced instead of sent, and neither is a record to the
Device it is about: a banned Device could not ask for its ban, because nobody
answers it and its paths close. Each author's first record
floods, so what stays eager is that author's first-arrival tree. At the
256-author limit, learning a new author evicts one entry. Every ten
seconds a Device checks one neighbour for missed
retained records. Departure is a direct one-shot notice. Healthy audio
intervals generate no diagnostic gossip. See [link messages](PROTOCOLS.md#1-neighbour-link-messages).

**Audio.** A publisher announces a Source with a promise. Listeners find a feed through their
neighbours, then set up a media path with the provider. The native engine does everything
with the sound; Erlang only controls it. See section 6.

**Time.** Every Device reads UTC for itself. Listeners place each stream on their own clock
and play it one shared Response time after it was captured. See section 5.

**Leaving.** A Device may leave at any time. A failed path is not a departure. Kick asks a Device to leave. A live ban prevents rejoining while peers retain it.

## 4. Components and roles

### Device

One identity (an Ed25519 key) and its local runtime, settings and consent. It runs
anywhere: phone, computer, headless box. It may have a screen, Wi-Fi, LAN or Bluetooth,
or none of them. It can hold several Sessions at once, each isolated, so leaving one
never stops another's audio. A Device is a speaker, a source, a microphone or any mix,
as its user allows.

**One configuration, and it belongs to the Device** (owner 2026-12-22). Approvals, the
Friendly/Strict choice, volume, speaker and every other setting apply in all its
Sessions; none is kept per Session. What a Session holds is shared by everyone in it and
is not configuration: its name, its Response time, who may go on air, give rights or
ban, and which Devices are on air.

**Several Devices on one desktop machine are intended (design choice,
2026-12-20).** A computer may run more than one Device at once, for example
the AVOIN app and a command-line Device with the web UI. One can be
stopped, updated and restarted while the other keeps the Session playing, so
a DJ or technician can update a running system. This needs: separate
identities, settings folders, control sockets and engines per Device; each
Device's capture excluding every BEAM Audio engine's output; and, when both
capture system audio, both taps muting the same original so the material
plays once per Device. Neighbours treat them as separate Devices; for
calibration they share one microphone and speakers and count as one position.

### App structure

- **Control layer (Erlang/OTP).** One BEAM VM per Device. It owns trust, keys,
  neighbours, routes, the Session clock, stream setup and supervision. It decides;
  it does not touch audio.
- **Audio engine (C++).** Executes. It never decides policy. One codebase, with a
  small shell per platform for the OS audio API.
- **UI.** Shows state and submits commands through the Device API. It holds no policy
  and carries no audio.
- **One program.** The headless `beamaudio` CLI and the apps behave identically and
  load configuration the same way. The CLI also serves a UI interface, so there is one
  product.
- **Device graph.** Each Device keeps a structured mirror of its own state. It is that
  Device's part of the network graph. The whole network graph exists only when someone
  collects the Devices' graphs.

### Communication

The gossip layer: signed records, promises and observations, forwarding and handling.
It carries control, setup and chat, never audio.

### Audio network

Stream management, packet encoding, relay, mixer with fades and levels, rerouting and
the timing described above. It is built on the engine, and Erlang controls it.

### Reception

An Erlang web service (WebSocket). It authenticates a Device, keeps live mailboxes,
introduces Devices that are connected now, and passes bounded opaque setup messages
between them. It issues time-limited TURN credentials. It keeps no Session membership
or history, does not read signed contents, and is never in the audio path.

### Monitor

An ordinary Device used for diagnosis, started with the `beamaudio` CLI. Inspecting is
what it does. It sends one request that spreads through gossip, so every Device that receives
it may answer with its device graph, and it merges the answers that arrive before its deadline
(10 s by default, 120 s at most). It may finish early once every Device named in the answers
has answered. A Device that does not answer is unknown, not absent. The Monitor cannot
command anyone, and what it gathers is not stored as Session history.

### Vocabulary

| Term | Meaning |
| --- | --- |
| Device | One identity and its local runtime |
| Session | The namespace of an invitation; not a separate service |
| Invitation | The link; a bearer credential naming the Session and its Receptions |
| Neighbour | A Device with a direct link to this one |
| Promise | A signed record a Device makes about itself or sets for the Session |
| Observation | A signed record about what a Device saw |
| Source, Subscription | Published audio, and a listener's intent to receive it |
| Media Session | A temporary native transport attempt for one stream |
| Response time | Shared delay from capture to playback |
| Right | What a Device may do in a Session (`grant`, `on_air`, `ban`); a promise its holder keeps |
| Device graph | A Device's structured mirror of its own state |
| Network graph | Device graphs collected from whoever answers |
| Consent | The user's local permission for microphone or system audio |
| Lease | A standing request that ends by itself unless its asker renews it |
| Watch | A lease for reports: "send me yours while I am watching" |
| Delegation | A Device on air asks a neighbour to do work it should not do itself |
| Rating | A Device's own word for how it is doing: delay (quick, average, slow) and availability (idle, working, busy); sent as the position of the word, shown as the word |
| Reception | Introduction and routing service |

### Leases and delegation

One pattern covers every standing request, so a Device never has to be told to stop.

1. **Ask.** The asker sends one signed request: what, how often (the interval) and how long (the lease). It goes to neighbours, or by gossip where the whole Session must hear it.
2. **Hold.** Each Device that accepts keeps one timer per asker and nothing else.
3. **Report.** When its answer has changed, and at most once per interval, the Device sends it straight to the asker. A quiet Device sends one heartbeat per lease.
4. **Renew.** The asker repeats the request before the lease ends, for as long as it still wants it.
5. **Lapse.** When the lease ends without renewal, the Device stops. Nothing is cancelled, and nothing is kept after.

A **Watch** is this pattern for reports. The graph subscription (open point 4) is a Watch. A
**Delegation** is the same pattern for work. The Delegator is a Device that should not do the
work itself, such as an on-air Device; its Delegate is a neighbour that does it under a lease and
reports back. The first Delegation is **Attract**: the Delegate asks its free neighbours to
nominate their best-rated Device as a neighbour of the Delegator, and the Delegator drops its
worst-rated one. Repeated every 5 to 10 s, good Devices collect at the front of a stream. Rating
(`ba_rating`) is what makes "best" comparable.

Rules: a lease asks only neighbours unless the Session must hear it; a Device accepts a bounded
number of leases and refuses the rest; a lease never outlives its asker by more than one lease;
and an answer is never required, since silence means unknown. A Watch that gossips to the whole
Session is allowed only for a Monitor in a small Session; at scale it must travel by neighbours
(open point 6).

## 5. Time

Time is its own section because gossip and playback both use it.

**No master clock.** Every Device reads UTC for itself. Its clock process starts from the
system clock at once, then asks an NTP server (default `ntp.metas.ch`) every 5 minutes.
A reading is four SNTP queries, and the reply with the shortest round trip wins. Corrections
up to 50 ms are slewed (500 ppm); larger ones step. The clock reads again after a resume
or a network change. UTC needs to be only roughly right (millisecond accuracy is enough),
because playback does not compare two Devices' UTC.

**Session time** is that UTC reading. Gossip uses it as the revision of every record.

**Placing a stream.** Each listener measures each stream's sender directly:
- the sender's RTCP sender reports (every 250 ms) give a line from stream position to
  Session time;
- the listener also sends the sender a clock probe every 250 ms (four timestamps, as in
  NTP) to correct the offset of those reports.

The listener maps the line onto its own audio clock. Erlang gives the engine the
mapping `session_ns = host_ns × (1 + ppm) + offset`, refreshed on each clock reading.
The engine follows it by changing rate, never by a step.

**Response time.** Every speaker plays a sample at its capture time on its sender's line
plus the Response time.
- It is a Session setting: `response_ms` from 0 to 10,000, whether it is Automatic, and
  Automatic's safety `margin` in per cent: Fast 50, Automatic 100, Safe 200.
- New Sessions start Automatic at 1,500 ms. AVOIN offers Fast, Safe, 150 ms, 3 s
  and 10 s; plain Automatic (margin 100) stays in the API and CLI, and a Session nobody has set
  yet shows no choice.
- Automatic's parameter is one number for the whole Session, and only a person changes it.
  Adjustments change the Response time, never the parameter.
- Choosing Automatic or changing its parameter asks every listener for its latest delay.
  If the value is too low for what is known, the writer raises it 250 ms later. It then
  listens for at least five and at most 20 seconds and settles on the highest target
  heard plus 20%, up or down. A listener silent throughout may drop out.
- Fixed settings keep delay measurements local.
- A new Session, or a new writer that has never set a value, first collects samples for at
  least five seconds and at most 20, until three seconds after the last rise of 25 ms or
  more in the peak target. It then uses the highest target seen plus 20%. If measured
  delay reaches 90% of the current budget meanwhile, it raises immediately.
  Afterwards Automatic and Safe listeners report only a target above the current budget
  or a mean delay strictly below 15% of it. Similar reports refresh after
  six seconds. The existing packet count and summed delay carry both cases.
- The formula below and the report thresholds above are the product's, in its
  response policy. A Device without one reports every changed delay.
- The slowest fresh listener mean `d` gives a target of `d + margin`, with
  `margin = 300 × ln(1 + d/200) × P/100` ms. Automatic has one
  parameter, -4 (fastest) to 4 (safest), and `P = 100 × 2^parameter`. The floor
  is `P` ms, so each step is slower than the one before. Below 0 it behaves as
  Fast (-1) does in this section, from 0 up as Safe (1). The ceiling is 10 s.
- Fast filters each listener's measurements before sharing or combining them.
  Wait for two batches, take the lower mean, then take the median of the
  latest three fresh batch means.
  While the budget can decrease, healthy listeners also refresh their
  reports so the slowest listener stays represented.
- Raise to 120% of the target within the ceiling. After warmup, Fast lowers
  to 120% of the current target after ten seconds below 70% of the budget.
  This requires a newer fresh measurement and works with one listener.
  Automatic and Safe lower only after two continuous minutes with a target below 70% of the
  setting and excess reports from at least two listeners. All tracked
  listeners must qualify with samples at most 12 seconds old. Missing
  evidence resets the timer. In those two modes single-listener sessions retain the calibrated
  setting unless an increase is needed or the parameter changes.
- No rule lowers the value, in any mode or right after a parameter change, until
  every listener heard recently (about two minutes) has a delay at most 12 seconds
  old. Raising does not wait. A listener never heard is not known to wait for.
- One Device writes automatic changes: the grant holder with the lowest Device ID, or
  without one the `on_air` holder. When it leaves, the next takes over within a minute.

## 6. Audio

Erlang decides and the engine executes. No sample and no encoded packet passes through
Erlang, and no decision is made in C++.

### 6.1 The central idea: audio that is placed, not streamed

Most audio systems play packets in the order they arrive. A jitter buffer smooths the
arrival times, and arrival decides when a sound plays. The stream is a pipe.

BEAM Audio does not work like that. **An audio packet is an object with a time and a
duration.** It says "these 4 ms belong at this moment on the Session's timeline". It may
reach a Device by any path, in any order, at any moment. The only requirement is that it
arrives before its moment, so the listener can write it into the right place in its output
buffer. The speaker then reads the buffer by the clock, not by arrival.

Think of numbered seats in a theatre. People can arrive in any order and by any door, as long
as they arrive before the curtain. The seat number decides where each one sits, not the order
they came in. A late arrival cannot take another's seat and push everyone along; that seat
stays empty.

For each packet, in practice:
1. It carries a timestamp on its sender's timeline, and a duration of 192 frames.
2. The listener converts that timestamp to a time on its own output clock:
   capture time on the sender's line plus the Response time.
3. The packet is decoded into the ring buffer at that slot.
4. The output callback reads the slot when the clock reaches it.

**What this makes possible**
- **Any path, any order.** Relays, a standby path and several providers all feed the same
  buffer. A duplicate is harmless, because the first copy to arrive fills the slot and
  later copies are dropped.
- **Sync comes from the clock, not from the stream.** Every Device plays the same sample
  at the same moment even though their packets took different routes and arrived at
  different times.
- **The Response time is the budget.** It is the time a packet has to find its way: more
  hops, a resend, a slower path. A larger budget means more paths and recoveries succeed.
  This is why latency is secondary.
- **Lateness is the only fault.** A packet that misses its moment is lost and its slot
  plays as silence with a fade. It never delays the audio after it, and playback does not
  wait or stretch for a missing packet. (Slow clock drift is a separate matter, handled by
  the resampler in 6.7.)
- **Recovery is simple.** A resent packet goes into the same slot it always belonged to.

**Why nothing else may change this.** Relaying, multiple providers, backup paths, loss
recovery, the shared Response time and per-listener synchronization all rest on this one
rule. Playing packets in arrival order, or adding an adaptive jitter buffer, would break
all of them at once. It is not an implementation detail and cannot be swapped out.

**Direction (planned, not built).** The packet is meant to become an audio object in the
fuller sense: it also has a place. Each Device would play it out of the speaker its 3D
location target calls for, at the moment the timeline gives it. Packets would travel
various paths, reach Devices eventually and on time, and be arranged per timecode and other
processing before output. Today only the time and duration exist; there is no location.

### 6.2 The audio engine

**Process.** On macOS, Windows and Linux the engine is its own OS process. Erlang starts it
as a port (`spawn_executable`, 4-byte length-prefixed messages) and it exits when Erlang's
side closes, with a parent-PID watch on Windows. On iOS, which cannot spawn processes, it
runs on its own thread inside the app with the same messages, so an engine crash ends the app.

**Where it lives.** `src/Audio/native/audio_engine` is one codebase for every platform. A small
shell per platform (`adapters/macOS`, `iOS`, `Windows`, `Linux`) owns permissions, the audio
session and the device callbacks, and calls two functions: `ba_engine_render` and
`ba_engine_capture`, each with the callback's host time. The Device's `ba_audio_device`
owns the native connection. A `ba_audio_engine` controller under each Session's
audio supervisor manages that Session's stream listeners and clock mapping.

**What it can do.**
- Receive: UDP and ICE, SRTP, replay and duplicate detection, FLAC decoding, loss recovery,
  the timestamp ring buffer, clock mapping, one resampling stage, mixing with fades, meters.
- Send: capture ring, FLAC encoding, SRTP sending, sender reports.
- Relay: forward authenticated packets to downstream connections.
- Report counters, levels and duplicate observations.

**How it obeys.** Erlang sends small commands with an `id`: `start_speaker`, `stop_speaker`,
`start_capture`, `stop_capture`, `connect`, `remote`, `disconnect`, `route`, `clock_map`,
`volume`, `delay`, `status`, `levels`, `response`, `hold_output` (keep the output open while a stream
is meant to play), `forward_route` and `upstreams` (relay targets and sources) and
`connection_stats`. Each is answered `ok` or `error` with that `id`.
The engine also sends unsolicited events, such as `capture_started`.

**Non-blocking in practice.**
- The audio callback and the packet loop never allocate, lock or throw.
- Capture hands samples to the packet thread through a lock-free ring.
- Erlang does not wait for audio; it sends a command and carries on with the reply later.
- Duplicate-packet metadata is recorded without waiting for the reporter.
- One read gets all levels, cached for the Device graph.
- A failed stream signal is simply retried on the next tick.
- ICE restarts make before break: the old path keeps carrying audio until the new one connects.

### 6.3 How a stream is set up

1. **Publish.** The user allows a microphone, or system audio with the `on_air` right. The
   publisher's Erlang starts a source and the engine's capture, then makes a promise
   `publication:<source>` holding the source descriptor and its incarnation.
2. **Find a feed.** A listener's Erlang asks its neighbours for the stream with a `seek`
   record, repeated every 500 ms and forwarded neighbour to neighbour up to 8 hops. Devices
   that have the stream answer with a `feed` record whose status is `confirmed`, or `capacity` when they are full. The publisher answers directly if it is
   reachable; so can another listener that already receives it. The listener keeps up to two
   providers: it plays from the first confirmed one and holds the second as standby.
3. **Listener speaks first.** For each provider the listener asks its engine for an ICE
   connection, then sends an addressed `listen:<source>` record: the incarnation, an
   attempt ID, an ephemeral X25519 public key and the ICE description.
4. **Provider answers.** It checks its own consent and the incarnation, asks its engine for
   an ICE connection, and answers with `stream:<source>`: its own key, the stream's SRTP key
   wrapped with the agreed secret (ECDH, HKDF-SHA256, ChaCha20-Poly1305), the SSRC, rate, a
   recent stream position and packet index, and its ICE description. Or it answers with a
   refusal and a reason. One stream key per capture lets the provider encrypt each packet once
   for all receivers.
5. **Connect.** Both engines run ICE and pick a path, then SRTP flows. Packets that arrive
   before the first sender report are dropped. Playback starts once the stream is placed on
   the listener's clock.
6. **Hold and release.** The listener sends a signed `flow:<source>` record to tell a provider to hold or release
   the standby path while keeping ICE open.

Who orders what: each Erlang orders only its own engine. The two engines never talk except
over ICE and SRTP. Erlang on each side talks to the other only through addressed gossip
records. Setup is bounded: signalling repeats every second until answered, and a worker that
has not opened in 15 s is stopped.

### 6.4 How a stream ends

- **The listener stops** (pause, unsubscribe, consent withdrawn): `listen:` becomes null,
  the provider closes the attempt, and the engine fades the stream out and removes it once
  silent, within 300 ms.
- **The source goes off air:** `publication:` becomes null and listeners stop. Capture stop
  waits up to 2 s for the engine to confirm; each native cleanup command takes up to 1 s.
- **Several Sessions are on:** the wish to be on air is the Device's, like its microphone and
  speaker. It applies to all of them and to one turned on later; each still needs its own right.
- **A Device restarts:** the wish is saved (`on_air_wanted`), so one that was on air goes on air
  again where it still has the right. Taking it off air, losing the right or an emergency stop
  clears it. This is an experiment (owner, 2027-01-02) and may be removed.
- **The on-air right is taken or refused:** in that Session the Device also stops wanting to be on air. When
  the right returns, its user presses ON AIR again.
- **The app is killed while on air:** its saved `publication:` still says on air. At the next
  start in that Session the Device takes it back, unless it is on air again.
- **Source changes** (a new incarnation, withdrawn permission) fence the old media. Recovery
  negotiates a fresh attempt instead of replaying stale buffers. The provider accepts the new
  attempt without waiting for the old ICE connection to fail.
- **Failure:** a lost transport is not a new publication. ICE consent checks find a dead path
  in 4 to 6 s and the standby takes over.
- **Network change:** the listener starts a new connection (ICE restart) and the provider
  follows. Playback continues from the same buffer.

### 6.5 Backup paths and relaying

A listener can receive the same stream over more than one path. All paths feed one receiver,
which authenticates, deduplicates and replays packets by SSRC, so extra copies do no harm.
The listener's Erlang decides which paths should send. It tells a provider with an addressed
record: `flow:<source>` to hold or resume in the ordinary case, or `observation:<source>`
(`duplicate` or `needed`) in the several-providers case. A held path keeps its ICE
connection open and only stops sending audio.

**Ordinary subscription: one active path, one held standby.**
- The listener opens the first confirmed provider for playback and opens a second one in a
  held state if another provider is available.
- After a capacity refusal or setup timeout the listener puts that provider
  last for 10 seconds. It can still retry if no other provider
  is available.
- If the active path closes or stops delivering, the listener resumes the standby at once.
  It does not wait for ICE to declare the path dead.
- On promotion, the subscription owner tells the engine which input is primary
  and updates the path it advertises to downstream listeners. A delayed packet
  from the previous primary cannot reverse that choice.
- Each provider advertises its chain from the origin. Both the original
  subscription and its alternate are checked when the chain changes. A
  path through the listener itself is invalid. The listener drops invalid
  alternates before choosing a replacement for an invalid subscription.
  Two eligible paths can still share an upstream relay.

**Several providers feeding one receiver: hold what adds nothing.**
- The engine reports each duplicate packet with its reason (`replay` or `too_old`), which
  connection delivered the first copy, and whether that first copy arrived in time.
- A path is a candidate for holding when it delivers the same packets later than another
  path. The evidence is 16 consecutive packets within a 250 ms window, always with the same
  faster path ahead. Any gap or a different winner resets the count.
- Then the listener tells the slower provider to hold. Nothing is lost, because the faster
  path already supplied every packet on time.
- A held path is tested every 5 s: the longest-held one is resumed for a moment so the
  evidence can be collected again. A resume is repeated on the next two ticks in case the
  addressed record was lost, and a later hold cancels the repeats. If the path is still only
  adding duplicates it is held again; if it now supplies packets in time, it stays.

**Relaying.** The receiver forwards authenticated packets to active downstream
connections without re-encoding them. Held connections can request individual
packets from history. The publisher only needs to serve its immediate listeners.

### 6.6 Packet recovery

- A receiver detects gaps in the RTP sequence or predicts missing packets
  when arrivals pause. The preferred wait is Response time multiplied by
  `secondary-switch-fraction` (default 0.2), bounded by jitter, playback
  deadlines and tracking capacity.
- A new highest sequence on the selected primary advances its arrival clock
  even if the receiver had already requested that packet. A standby repair
  can fill the gap while the primary remains stalled.
- A NACK (`BANK`, SSRC, count, up to 64 sequence numbers) requests missing
  packets across inputs in turn. Retry spacing follows measured round trips.
  Requests stop at the playback deadline or after 16 attempts per packet.
- The sender, or a relay, resends from its history of the last 512 packets, about 2 s at
  250 packets per second, exactly as first sent.
- Recovery works within the Response time. A packet that does not arrive in time plays as
  silence with a fade, and playback resumes in sync.

### 6.7 Packets, headers and buffering

**On the wire.** Each packet is one RTP packet protected by SRTP.
- RTP version 2, payload type 96, a 12-byte header. SSRC identifies the stream; the 16-bit
  sequence number orders it; the 32-bit timestamp counts samples at the stream's own rate.
- The payload is one FLAC block: 192 frames of stereo, 24-bit audio (4 ms at 48 kHz, 250
  packets per second). The rate is the capture device's own, any standard FLAC rate from
  8 to 192 kHz; the sender never converts it.
- A block of incompressible noise is nearly raw, about 1.2 kB with headers. That is the
  largest size that crosses TURN and tunnels without fragmenting, so blocks do not grow.
- SRTP uses AES-CM-128 with HMAC-SHA1-80. Late joiners receive the sender's 48-bit packet
  index so they can synchronise libsrtp's rollover counter before the first packet.
- Control packets on the same connection: SRTCP sender reports every 250 ms, clock probes,
  and NACKs.

**From the network to the speaker.**
1. The packet thread authenticates and deduplicates the packet, then decodes the FLAC block.
2. It places the samples in a ring buffer indexed by RTP timestamp. The ring holds the
   longest Response time (5 s) plus 0.25 s.
3. The output callback reads by time: the sample's time on the sender's line, plus the
   Response time, converted to this Device's hardware clock. A fixed delay on a shared clock
   removes the need for adaptive jitter buffering.
4. One resampler (libsamplerate) converts from the stream's rate to the output device's. It
   slews by at most 1,000 ppm to follow clock drift.
5. A hole or overlap of more than 5 ms in the device's timeline, or an error above 20 ms,
   moves the player to the right position once, with a crossfade.
6. The mixer fades every change in 20 ms. It averages the streams it plays, keeping the final
   mix in full scale, and the speaker meter measures that mixed signal.

**On the sending side.** The capture callback writes into a lock-free ring (65,536 frames).
The packet thread encodes FLAC blocks, sends SRTP packets and keeps a history for resends.
The sender follows its device clock as a line on Session time. It leaves a hole as missing
blocks and drops repeated frames.

### 6.8 ICE, STUN and TURN

- **Where they run.** Media paths use libjuice in the engine. Gossip paths between
  neighbours use the `ex_ice` library in the Erlang layer. Both take the same STUN and TURN
  settings.
- **ICE** gathers candidate addresses (local, public via STUN, relayed via TURN), checks
  pairs and picks a path. Each sender and receiver pair has its own connection.
- **STUN** tells a Device its public address. The default server is
  `stun.l.google.com:19302`.
- **TURN** relays media for pairs that cannot connect directly, such as symmetric carrier
  NAT or Wi-Fi that isolates clients. Reception gives connected Devices time-limited TURN
  credentials, renewed at half their lifetime.
- **Cloudflare** runs the TURN relay we use (see deployment). Reception also supports your
  own coturn.
- **Network changes.** A Device checks its addresses every 2 s, and at once on iPhone path
  notifications. Tunnel interfaces (VPNs, Xcode's link) are ignored. A change starts new ICE
  connections, which offer TURN relays at once: mobile data often allows no quick direct
  path, and ICE moves to a direct one when it works. A first connection still tries without.
- **Diagnosis.** When a direct path fails, check the ICE log for `relay:` candidates first.

## 7. Implementation

### 7.1 Process hierarchy of one Device

Device services use local OTP names. Session processes use the tab ID and
role within this node. See the [ownership inventory](OTP_OWNERSHIP.md).

```
swarm_device_sup                     rest_for_one: later children depend on earlier ones
├─ swarm_settings
├─ swarm_permission_pg               pg group for permissions
├─ swarm_published_state             pg group for publications
├─ swarm_local_graph                 the device graph: this Device's mirror of its own state
├─ swarm_device_config
├─ swarm_saved_sessions           Session links saved for return
├─ swarm_reception_sup               one_for_one; one swarm_reception_connection per Reception URL
├─ ba_audio_device                one native control connection for all Sessions
├─ swarm_tabs_sup                one_for_all: both restart together
│  ├─ swarm_trees_sup        one_for_one; one tree per open Session
│  │  └─ swarm_sup <id>      one_for_one
│  │     ├─ swarm_gossip_store       own records and Session settings, saved for this Session
│  │     ├─ swarm_reception          mailbox and routing for this Session
│  │     ├─ swarm_join               joining; starts the runtime below
│  │     └─ swarm_runtime_sup   rest_for_one, stops when swarm_membership ends
│  │        ├─ swarm_membership         membership; neighbour search and repair (module swarm_neighbours) run inside it
│  │        ├─ swarm_gossip          the Device lane: forwards records between neighbours
│  │        ├─ swarm_gossip_lanes_sup   one_for_one; one swarm_gossip_lane per other lane (section 9, point 13)
│  │        ├─ ba_session_device_sup  rest_for_one
│  │        │  ├─ ba_session_alignment   the delay in force and its storage
│  │        │  ├─ ba_session_device_handler
│  │        │  ├─ ba_session_device_worker_sup   local audio attempts; children built by the handler
│  │        │  ├─ ba_audio_observer
│  │        │  ├─ ba_session_volume   the last volume anyone set
│  │        │  └─ ba_calibration   an application's calibration rounds, if it brings them
│  │        ├─ swarm_reads           signed requests and answers
│  │        ├─ swarm_device_facts
│  │        ├─ swarm_collection   bounded collections
│  │        ├─ swarm_watch        the graph Watch
│  │        ├─ ba_delay_watch     delays for the Response time
│  │        ├─ swarm_direct_path  paths to neighbours
│  │        ├─ ba_playback_control
│  │        ├─ ba_response_time   Response time measurement and policy
│  │        ├─ ba_rating
│  │        ├─ swarm_clock_sup → swarm_clock
│  │        ├─ swarm_chat            last: restarts alone
│  │        ├─ ba_streams_sup     started on demand, before audio
│  │        │  └─ ba_stream_host     this Device's streams (ba_stream_builder, ba_stream_routing; payload: ba_stream_payload)
│  │        └─ ba_audio_sup       started on demand, after streams
│  │           ├─ ba_audio_engine    Session controller for the shared native engine
│  │           ├─ ba_audio_source    one per published Source
│  │           └─ ba_media_session   one per stream being received
│  └─ swarm_tabs                 coordinator; saves and restores Session trees
└─ swarm_stall
```

Rules: use supervisors, links and monitors for local lifetimes. Never persist PIDs,
sockets, buffers or monotonic deadlines. Slow work runs in tracked jobs that report back
to their owner, and a closed Session rejects their late results.

### 7.2 Records

Every gossip record is a signed COSE Sign1 object, signed under the domain
`beamaudio-gossip-record/v4:` plus the Session ID. Fields: `author` (key), `join` (the
author's join certificate), `topic`, `value`, `revision`, and `subject` for topics
addressed to a Device. `revision` is the author's Session time in milliseconds and must
increase strictly. Newer revisions replace older ones. A record dated up to 5 minutes ahead
is accepted.

| Topic | About | Lifetime | Delivery |
| --- | --- | --- | --- |
| `here` | self (orderly leave) | 10 s | neighbours |
| `privileges` (a Device's rights) | self | until replaced | river |
| `wish:<what>` | self | until answered | river |
| `privilege:<…>` (a right given or taken) | a Device | until replaced | river |
| `ban` | a Device | until replaced | river |
| `session_name`, `response_setting` | the Session | until replaced | river |
| `publication:<source>` | self | until replaced | river |
| `playback` | self | until replaced | neighbours |
| `response` | the Session | 160 s | river |
| `chat:<id>` | the Session | 1 hour | river |
| `path` | a Device | 60 s | setup |
| `neighbour_search`, `neighbour_callback` | self, a Device | 20 s | introduction, setup |
| `neighbour` | a Device | 8 s | neighbours |
| `listen:<source>`, `stream:<source>` | a Device | until replaced | path |
| `flow:<source>`, `observation:<source>`, `seek:<source>`, `feed:<source>` | a Device | 60 s | path |
| `kept:<promise>` | a Device | until replaced | river |
| `request:<id>`, `answer:<id>:<n>` (a read of one Device's private state) | a Device | 60 s | path |
| `playback_step`, `playback_result` | a Device | 30 s, 60 s | river |
| `collect_request:<id>` | the Session | up to the longest allowed collection | river |
| `collect_answer:<id>[:<n>]` | a Device | up to the longest allowed collection | path |

A Device does not announce itself. Another Device's name, whether it takes playback
requests and whether its audio has an error are read on demand, once per Device, with the
public capabilities read (`swarm_device_facts`, which uses `swarm_reads`), and kept while that Device
is shown.

Size limits: a topic name at most 160 bytes. A signed record is at most 1,090 bytes
(`RECORD_MAX`) so that it fits one datagram; nothing is split. Within that, a chat line is at
most 800 bytes and a path's candidates 640 in all; an answer block holds 760 bytes. A datagram
on a direct path is at most 1,200 bytes, and a packet through Reception at most 32,768. Streams offer the format `engine_flac_srtp_v3`.

### 7.3 Protocols

Wire formats, keys and the join certificate, and the rules for rights and Session settings are in
[PROTOCOLS.md](PROTOCOLS.md), which also holds the Reception boundary and the timers and deadlines.

| Layer | Protocol |
| --- | --- |
| Device ↔ Reception | WebSocket (wss), Ed25519 challenge, domain `beamaudio-reception/v1:`; capability-addressed mailboxes; bounded opaque envelopes |
| Neighbour links | ICE direct paths (Erlang side) carrying signed gossip records |
| Media (section 6) | ICE (libjuice) → SRTP (libsrtp) → FLAC (libFLAC), RTCP sender reports every 250 ms, NACK and resend for loss |
| Erlang ↔ engine | length-prefixed Erlang terms over a port (stdin/stdout, 4-byte header); in-process thread on iOS |
| Engine ↔ OS | `ba_engine_render` and `ba_engine_capture` with the OS callback's host time |
| UI ↔ Device | local Device API (HTTP/SSE for web UI, host bridge for apps) |

Media packets are 192 frames (4 ms at 48 kHz). A 24-bit stereo FLAC block that doesn't
compress is about 1.2 kB with headers, which is the largest datagram that crosses TURN
and tunnels safely. The media key is made by the sender and delivered wrapped by an
ECDH/HKDF key from each side's ephemeral X25519 key in the signed stream setup.

### 7.4 Deployment

| Piece | Where | Notes |
| --- | --- | --- |
| Reception | Render web service `beamaudio` (Docker, Erlang/Cowboy) | `wss://beamaudio.onrender.com/reception`. Render's proxy drops a WebSocket idle for about 100 s, so Reception pings each connection every 60–90 s at random times. |
| TURN | [Cloudflare's relay](https://developers.cloudflare.com/realtime/turn/) | Reception fetches the credentials and limits how many it gives out. It needs `BA_TURN_CLOUDFLARE_KEY_ID` and `BA_TURN_CLOUDFLARE_KEY` ([guide](../services/reception/README.md#turn-relay)). |
| Clock | NTP (`ntp.metas.ch` by default) | Four queries per reading, shortest round trip wins, every 5 minutes. |
| Apps | iOS, macOS, Windows | Linux has a no-sound lab shell; Android has the runtime and audio adapter, tried only on emulators. |

### 7.5 Timing constants (current values)

Neighbour search 20 s, retry backoff 5 s doubling to 60 s; pending direct path 12 s;
Reception connection 5 s, handshake 10 s, retries 0.5 s to 10 s; feed requests every
500 ms; stream setup 15 s; collections idle 2 s, at most 10 s by default (120 s cap);
promise lapse 45 s. These are maximum waits, not delays added to successful work.
The full table, with where each value lives and which are still unexplained, is in
[PROTOCOLS.md](PROTOCOLS.md#5-timers-and-deadlines).

### 7.6 Code structure rules

The system is parts that can be used alone, not one program. These rules say how the Erlang code
is cut. They are agreed; the code does not follow them everywhere yet.

1. **Layers.** Swarm owns networking, state and the Device API. Audio adds
   streams, engine control and playback. Apps supplies the CLI, host bridges
   and OTP application. The ordered parts are listed in
   `tests/Swarm/control/dependency-check.escript`.
2. **Calls go down.** A module calls its own layer or below, never above. Upward information moves
   as published state or messages. The check runs with the tests; the known violations are listed
   in `tests/Swarm/control/dependency-baseline.txt` (none today) and the list may only shrink.
   The same check rejects calls from Swarm to Audio and calls from either library to Apps.
3. **Context is passed in.** A component takes the Session, its settings and its clock as arguments.
   It does not look them up from the environment (`swarm_scope`, `swarm_settings`: 249 and 84
   calls today). The process that starts a component reads them once. This is what lets a
   component run alone.
4. **One result shape.** `ok`, `{ok,Value}` or `{error,Reason}`. An absent value is `undefined`
   inside the system; `null` exists only in JSON at the edge, where it is converted.
5. **Ids are bytes.** A Device or Session id is a raw binary everywhere inside, as on the wire.
   Hex appears only at the edge: JSON, the CLI and logs.
6. **One lab surface.** Everything that exists only for tests and labs sits behind one
   explicit setting and is listed in one place: the engine's loss injection, crash op,
   null output and recorder, and the Monitor's chat file. Production paths do not mention tests.

**Direction: separate services.** The audio side should not have to live in the same process as the
gossip side. Today the engine is already its own OS process, but its owner (the stream code) runs
inside the Session process tree. The target is small headless services, each doing one job, and an
organiser that tells them which Session to join. An audio service then needs only two interfaces:
the engine control protocol (27 operations) and the stream contract (the `listen:` and `stream:`
records of section 6.3). It receives its Session as an order and does not take part in gossip.

#### Erlang coding conventions

1. Use typed atoms for finite choices. Encode and decode explicitly at
   protocol boundaries. Keep arbitrary identifiers binary.
2. Give fixed-shape maps a common constructor. Update existing keys with
   `:=` and use `=>` for new entries.
3. Match related fields together and use function clauses for distinct cases.
4. Keep process messages small and avoid capturing unrelated state in workers.
5. Reuse computed values and indexes. Avoid unnecessary intermediate lists,
   repeated appends and sorting to select a single result.
6. Specify module interfaces with types and specs. Check them with Dialyzer.

### 7.7 Device consent

Consent is Device-local and shared across Sessions. Session admission and
privileges do not grant microphone, playback or Inspect access. UI commands
use the shared Device configuration and request/approval path.

[Device rights and consent](DEVICE.md#membership-rights-and-local-consent)
supply the public operations. Audio defines how operations map to resources
in `ba_audio_policy`. The existing `swarm_device_config` owner stores choices
and invalidates tokens. Audio workers check them during execution. Native code
executes media operations. A missing/stale permission view must not authorize work.

**Limits of what is checked.** Do not infer physical silence from an Erlang acknowledgement, or treat local
ETS/token checks as protection against arbitrary compromised code in the same VM.
Session recovery, pending asynchronous work and native cleanup need the
[OTP ownership review](OTP_OWNERSHIP.md). Hardware/crash-path claims require
matching-platform tests. Current startup restores configured grants; the older
claim that every permission-owner restart forces all grants OFF is not current.

The earlier audit of removed PCM helpers, GStreamer/LibWebRTC paths, native
ACK protocols and speculative isolation/ledger designs is
[archived](old-stuff/2026-12-07/CONSENT_ENFORCEMENT.md), not current coverage.

### 7.8 Names and stable identifiers

- Application: `ba_device`; entry point and CLI command: `beamaudio`.
- The prefix of a module, process or table names its layer: `swarm_` for everything in
  `src/Swarm/` and what else works without audio, `ba_` for audio, its apps and native
  exports, `avoin_` for the product. `device` for the Device layer in `src/Device/`
  and its tests. Configuration: `BA_*`.
- `ba_response_policy` and `ba_product_manual` are optional modules a product may supply;
  the core looks them up by these names.
- Product applications: AVOIN; shared Swift UI package: AVOINKit.
- Session trees: swarm_sup; tabs: swarm_tabs; namespace: swarm_scope.
- Invitations: current `beamaudio://s/<ticket>` format only.
- Terminology is in the glossary (section 4), including the distinction between Ban and Kick.

Keep identity seeds, platform Keychain/DPAPI identifiers, established invitation
schemes and transport authentication constants stable. A source rename must not
create a new Device identity or silently change the Reception contract.
Never persist runtime PIDs, sockets or monotonic deadlines as ownership evidence.
The earlier namespace migration is historical, not an instruction to rebuild
or redeploy Reception for ordinary feature changes.

Folders: [where things live](BUILDING.md#where-things-live). Current commands: [CLI](../src/Apps/cli/README.md).

## 8. Limitations and restrictions

- **Not proven:** playback alignment across physical speakers. The checks measure
  software timing only.
- **Not implemented:** Android system audio; Linux hardware audio; Reception that serves only joins
  (settled Devices still hold a WebSocket and a ping today).
- **Servers:** one Reception instance, a single point of failure for joining and for new
  relay credentials. Every relayed stream passes through Cloudflare's relay, which charges
  for traffic above its free part. The relay is a fallback, not part of the
  design's cost model, but where many Devices sit behind carrier NAT or isolating Wi-Fi it
  carries real traffic.
- **Strict NATs and mobile data:** some networks, such as a school or work network, make
  every direct path fail, and the mobile-data failure is still under investigation.
- **iPhone:** the engine runs in the app's process, so a crash ends the app. Background
  audio keeps the app alive only while an audio session stays active. The engine holds a
  silent output open for that reason, and the OS won't let a background app open a new
  session.
- **Updates:** Devices should be updated together; the stream format name changes with
  incompatible versions.
- **Privacy:** gossip is sealed for the Session, but Reception still sees who connects,
  when, and from which address. The invitation is a bearer credential: anyone holding the
  link can join and read the Session. PRIVACY.md is more cautious than the code (open point 2).
- **Trust:** rights are promises. Peers check that messages are authentic and
  admitted, not that the claimed right was truly granted.
- **Removing Devices:** A kicked Device can rejoin with the invitation. A ban applies to a Device key.
- **Peak levels:** under investigation; see the planned unit test.

### Acoustic calibration and distributed DSP (planned)

Automatic Response time estimates a Session playback budget. Physical
alignment requires measuring the sound that reaches a microphone. The
[proposed first DSP task](old-stuff/2026-12-27/PLAN.md#distributed-dsp-and-automatic-acoustic-calibration)
measures relative arrival times and levels, then verifies corrections at
the listening position. The Device owns consent and Session scheduling.
Native components generate, capture and analyse signals. Only control,
timing metadata and bounded results cross into Erlang.

## 9. Open points for the owner

1. Keep live ban retention separate from saved rights and voluntary departure.
2. **Update PRIVACY.md.** The code seals Session messages with a key Reception does not have
   (`swarm_authentication`). PRIVACY.md says control messages are not necessarily hidden from the
   Reception operator, which is more cautious than the code.
3. **Backup path behaviour.** The [four-Device check](../tests/Swarm/control/README.md#audio-failover)
   exercised interruptions and primary promotion with a backed listener.
   Section 6.5 describes path validation. Whether the alternate survives a
   particular upstream failure depends on which relays the two paths share.
   Coverage during departures remains open.
4. **Graph subscription (built for CLI and web UI).** The earlier UI repeated a one-shot
   `collect_request` for every update. That request uses `now_only` and brute gossip.
   In the 24-Device run it cost about 0.8 MB per Device in 13 minutes,
   roughly 1 KB/s each, before a single report travelled. A report is small: in the 59-Device run the
   median was 3.2 KB, 1.6 KB compressed (largest 1.7 KB), 89 KB for the whole Session. So the cost is the
   asking, not the answers, and a Watch (section 4) removes it:
   1. **Ask.** The asker signs one `watch_graph:<id>` record (`id` random, kept for the Watch's life) with
      `interval_ms` (a Device clamps it to 5 to 60 s; 10 s by default) and the lease as `expires_ms`. It is
      a retained river record, not `now_only`, so it uses the tree (point 12.1: about 300 bytes once per
      Device instead of about 10 copies), and a Device that joins during the lease gets it in its
      greeting and starts by itself.
   2. **Hold.** The Device keeps the record, which it does anyway, and the neighbour it arrived through
      (`reply_via`, today chosen by the name `collect_request:`; by a topic flag as point 11 says). A
      renewal is a new revision, so the route is chosen again each time and a Device whose parent left
      is without one for at most a renewal; its report is dropped, never queued. A Device holds at most
      four graph Watches and ignores the rest.
   3. **Report.** Every interval, at an offset taken from a hash of its id so that the asker sees a steady
      stream and not a burst, a process of its own (never the Device's) builds today's report
      (`ba_device_report:report`) and sends it as today's `collect_answer:<id>:<n>` blocks, relayed up
      the reverse route (`send_addressed`). Always, not "when changed": counters change every second, so
      the report is its own heartbeat. Answers keep today's format, so reassembly and its 32 x 720 byte
      limit are unchanged.
   4. **Renew.** While something is watching, every 20 s with a 60 s lease, as the delay Watch (point 10).
      A one-shot, such as `monitor --output graph --wait N`, asks with a lease of N and never renews.
   5. **Lapse.** Without renewal every Device stops within a lease; nothing is cancelled.
   **The asker keeps one row per Device in a table**, the newest report with its arrival time, which
   anybody reads like the graph (`get/3`), so reading never causes traffic and a UI can read as often as
   it draws. A Device unheard for three intervals shows as stale, not gone; when the Watch lapses the
   table is cleared. A one-shot ends on its time or report budget, without requiring
   a response from each named neighbour. This replaces the graph part of `swarm_collection`
   (`monitor_graph`, `partial`, graph blocks), `session_connection_graph_so_far` and the UI's repeated
   request. `devices` and `monitor` stay as they are: small, rare, one-shot.
   **Cost (estimates from the sizes above, not measured).** Asking: one record per Device per renewal,
   about 25 bytes a second, against about 1 KB/s. Reporting: each report travels its hop distance to the
   asker. At 300 Devices and 10 s the asker receives about 480 KB per interval, 48 KB/s, so each of its
   13 neighbours carries about 3.7 KB/s; at 3000 Devices ten times that, which is where the first
   version stops (below).
   **Older Devices (point 8).** The topic is new, so an older Device rejects it, does not forward it and
   never answers: it shows as silent, as a Device that fails to answer does today. The one-shot keeps
   `collect_request` for `monitor_graph` until we decide to retire it; nothing forces an update.
   **Checks.** Unit: a Device answers every interval inside the clamp and stops at the lease; it refuses
   a fifth asker; a renewal changes the route; the offset is the same for the same id and inside the
   interval; the asker replaces a row and marks it stale after three intervals. Local 12-Device Session:
   one ask, no `collect_request` sent during it, a complete graph within an interval plus its offset,
   a stopped Device goes stale, and with the asker gone the answers stop within a lease.
   **Not in the first version.** A bound for large Sessions, as one more field of the same record: a
   `hops` radius, or a sample (only Devices whose id hash mod k is 0 report), which fits the plan to read
   the Session as statistics first and costs one comparison on the Device. Whether a Device rated busy
   should lengthen its own interval (a Watch should never load a struggling Device, but then the
   reports that matter most come least); needs measuring. Delta reports (the counters differ every
   time, so little is saved). Who may ask: any member, as today, because the report is already public
   to members.
   **As built (`swarm_watch`; the delay Watch moved to `ba_delay_watch` on 2026-12-25).** One process under the Session holds both ends; it is the first user of
   the pattern in section 4, and the delays (point 10) are to be its second.
   - **Route.** `reply_via` is now chosen by a topic flag (`route`) in `swarm_gossip_record`, not by the
     name `collect_request:`; `watch_graph:` and `collect_request:` carry it. A Watch's answers need
     not name the revision a relay holds, since a renewal may not have reached it yet. The Watch is
     keyed by its author (`subject => self`), one record per asker and id.
   - **Device.** `watched/3` keeps at most four live askers (`?ASKERS`), clamps the interval to 5 to 60 s
     and reports every interval at `phash2(Self,Interval)` into it (`offset/3`), through
     `swarm_collection:request/3`, which already builds the report in a process of its own and splits it
     into blocks. A Watch whose deadline passed is dropped at its next timer. Nothing else is kept.
   - **Asker.** `ask(Interval,Lease,Session)` returns the id of the Watch of that interval and publishes
     a new revision only when half the granted lease (at most a minute) is gone, so renewal needs no
     timer: it rides on the asking. Blocks of one report must arrive within 2 s of each other; the
     newest report per Device is a row in a table the owner alone writes (`rows/1` reads it without a
     call), and a sweep every 20 s drops the rows of a Watch whose lease lapsed.
   - **Reading.** `session_graph_watch` (`interval_ms`, `lease_ms` up to 120 s) is one call that renews
     the Watch and returns the graph so far, own report included. Names travel in the reports, so
     asking and reading are the same cheap call. `beamaudio monitor --output graph --watch` repeats it
     each second with a 10 s lease until every Device the Session knows has reported (exit 1 at
     `--wait`, default 30 s); `session-load.py` runs it after the join check.
   - **Checked.** Unit tests for the offset, the cap, the clamp, lapse, renewal, block assembly, the
     stale-block rule and the sweep; the gossip tests for the topic's deadline and the route; a local
     12-Device Session: 13 of 13 reported in 5 s. In that run the first two revisions of a new author's
     Watch cost 32 KB over 13 Devices before the tree settled.
   **The UI.** The connection graph dialog calls `session_graph_watch` (5 s interval, 30 s lease) instead of
   a blocking `session_connection_graph` plus `so_far` polling. A call is local and returns at once, so the
   page reads again after 300 ms while more Devices keep reporting for the first time and every 2 s after
   that (`readDelay`), and the pieces of a large Session appear as their reports arrive. Stopping Live or closing the dialog
   stops automatic renewal. Reporting ends when the lease expires unless a reader renews it.
   Local and Global each keep card positions until the displayed Device IDs change. The local graph is read every 10 s as before.
   **Not built.** `collect_request` stays for the one-shot and for older Devices; `session_connection_graph_so_far`
   has no caller left in the page. A `hops` or sample bound and the busy interval are still open.
5. **Per-stream timing readings (not built).** Two on-air Devices on one Mac gave a flanger on
   the iPhone XR: each stream is aligned by its own sender's Session clock and its own clock
   probe, so two senders on one clock can still sit a few ms apart. No reading shows each
   stream's clock offset or probe round trip, so the gap cannot be measured. Adding both to the
   speaker stats would show it. Owner: maybe, after the 300-Device test.
6. **Scale by relays, not by knowing the Session (idea).** A home cinema reaches about 20 ms
   over cable; a large event can pay for about 1000 strong relay VMs that also do DSP, so most
   Devices prefer them and the Response time could fall toward 1 s even at a million Devices.
   That only works if nobody reaches beyond their neighbours: no Session-wide gossip, no
   Session-wide collection. Keep every new feature compatible with that. Also an idea: the
   broadcasting Device sends to at most 2 neighbours, which form the core relay layer; a
   helper neighbour (not the on-air Device) finds fast Devices and attracts them to the front.
   The vocabulary for lease, watch and delegation is in section 4. Attract is not built.
7. **Synchronized source playback (planned).** The Mac tap currently leaves
   the source app audible. The [goal](old-stuff/2026-12-27/PLAN.md#synchronized-playback-on-the-source-mac)
   is to suppress that immediate copy and schedule the captured audio locally
   on the Session timeline. A [virtual output and shared native engine](old-stuff/2026-12-27/PLAN.md#os-audio-driver-and-shared-engine)
   are options for integrating other applications and sharing hardware timing.

8. **Wire changes only add (decided).** Names stay as they are on the wire; numbers for field names
   are dropped. A name, topic, frame kind or field is never reused for something else, never
   changes meaning and is never removed while any Device could still send it; a change is a new
   name beside the old one (the way Datomic never changes a fact, only adds one). A Device with
   software a year old keeps working at its own level: it does not understand the new name, rejects
   it and counts it as rejected, and goes on with the rest. No update is forced. Consequences:
   - A new field in an existing record or report is not an addition for an older reader, because
     today's readers reject any extra field (`swarm_json:exact`, the `map_size` check of a graph
     report). Readers must tolerate unknown fields. Until every Device does, a new datum travels in
     its own new topic or frame kind, which older Devices drop without harm. The graph report's
     `gossip_kinds` and `rating` fields break this rule today, and the `announce` and `prune` frames
     are counted as rejected by an older neighbour. They need the tolerant reader, or their own
     report kind.
   - An old neighbour never prunes, so it always receives full copies, and a Device should stop
     sending `prune` to a neighbour that has never understood one.

9. **What a record's signature and join certificate are for (analysis).** A frame is sealed with the
   Session's envelope key, so outsiders and Reception can neither read nor inject. The author's signature
   lets only the holder of a Device's key write as that Device; it matters where a record decides
   rights, settings or audio (`privileges`, `privilege:`, `ban`, `session_name`, `response_setting`,
   `wish:`, `publication:`, stream setup), and where others forward it. The join certificate is signed by
   the invitation key, which every member derives from the secret, so any member can issue one for any Device ID: it
   proves only that the author holds the link, which the seal already proves. It is 66 of a small
   record's 246 bytes. Neighbour-only topics (`playback`, `rating`, `here`, `neighbour`) are never
   forwarded, so the link already names the author, and they are 3.6% of gossip bytes. In a
   12-Device run `response` was 30%, `kept` 27% and `collect_request` 16% of gossip bytes, because they
   flood the Session. Older Devices require both fields in every record, so nothing is dropped from
   existing topics (point 8); a cheaper shape is only for new data. Not decided.

10. **Delay reports (built) and `kept` (designed) without flooding.** Only one Device uses the
    listeners' delay reports to choose the Response time: the Automatic writer.
    It needs the slowest fresh mean, the latest report time, how many listeners reported and whether
    all are fresh (`estimate`, `can_lower`, `all_fresh` in `ba_response_time`), and a slowest value is
    a maximum, so it can be folded on the way. Every other Device only displays a delay or rates itself.
    So `response` becomes a Watch (section 4), folded along the tree the Watch itself draws:
    1. **Ask.** While the setting is Automatic and ready, the writer gossips a `watch_delay` record
       (lease 60 s, renewed every 20 s). It is the one Session-wide record, once per lease. A Device
       answers only a Watch whose author holds the grant.
    2. **Hold.** A Device remembers the neighbour it first heard the Watch from, its parent, as
       `collect_request` replies already do. It keeps nothing else.
    3. **Report.** When its own batch or a child's summary changes, and at most once a second, it sends
       its parent one `fold` frame (`swarm_fold`): listeners, slowest mean, oldest and newest report time,
       the sum and count of means and how many hops it has travelled. The frame is sealed and unsigned;
       the link names the sender. Its size does not depend on the Session's size. The writer allows
       a second of lateness for each hop when it decides what is fresh. Summaries that go stale leave
       the next one.
    4. **Lapse.** Without a renewed Watch every Device stops within one lease. A Device that leaves is
       replaced at the next renewal, when its children choose a new parent.
    5. **Result.** The root summary gives the writer exactly what it uses today. The writer also
       publishes it, signed, as a `delays` record when it changes, at most every 10 s (listeners, mean,
       slowest in ms). A Device's rating compares its own delay with that mean. The Monitor's Device
       rows still show the delay each Device flooded itself, so a Device that answers a Watch shows none.
    A forged summary from a parent can mislead the Response time, as a member's own report already can;
    a Device with `on_air` or `grant` can override it, and the setting stays signed by the writer.
    **Older Devices (point 8).** One that does not know `watch:delay` goes on flooding `response`, and the
    writer keeps reading those records into the same table, so both work together. A Device sends `fold`
    only to a parent that has said it reads it. Nothing is removed.
    **Built.** In a 12-Device local run `response` went from 30% of gossip bytes to none: no listener floods
    once it has a Watch parent, and about 110 `fold` frames (counted under `repair`) carried the delays. A
    Device records a Watch even before its author's grant has reached it, rechecks the grant every second
    and answers only while the author holds it. A receiver must accept `fold` frames of any length; they
    are a small map, not a run of 16-byte fingerprints. Not run on Azure.
    **Effect.** In the 12-Device run before it, `response` was 30% of gossip bytes. At 360 Devices every Device now
    receives every listener's report each interval, about 360 records of 500 bytes. Under the fold it
    receives one small frame per child (about 9 at most). That is an estimate, not a measurement.
    **`kept`.** Its only producer is a listener's observation of a publication (`ba_stream_builder`), and
    every Device reads it, because each decides for itself when a promise has lapsed
    (`publication_observed`) and its author renews. The people who depend on a publication are the ones
    that receive its stream, so the observation could travel the stream path to its publisher, and
    only their neighbours would need it. Not designed yet: who else needs a lapse (a Device that only lists
    the source), which would be read from `publication_observed` first. `kept` is 27% of gossip bytes in
    the same run, so it comes second.
11. **The Watch belongs in the network layer, not in the Response time (built for the graph and the delays).** Point 10
    put the Watch, the parent, the lease, the `fold` frames and the `delays` throttle into
    `ba_response_time`: about 44 of its 585 lines. That is protocol, and the Response time should only
    decide what a delay means (target, raise, lower, what is fresh enough to lower). The same
    ask, hold, report, renew, lapse shape (section 4) already exists twice more, so it is named once.
    **What was found when the other users were read**
    - **Parent.** `swarm_gossip` already remembers the neighbour a request first came through for
      `collect_request:` (`reply_via`, set in `keep/6`), and point 10 added a second way to learn it
      (`from` on a delivered record). One place should do it: a topic flag says "remember who sent
      me this", and everything that answers up the tree reads that.
    - **`collect_answer:` (`swarm_collection`).** Already ask, parent, report. It does not fold, because
      graphs cannot be merged. It would only share the parent and the lease, not the merge.
    - **`kept:` (`ba_stream_builder`).** A publication already is the ask, its lifetime is the lease and
      `renew` is the renewal; only the parent differs, because it is the upstream neighbour on the
      stream, not whoever sent the record first. Its merge is small: per revision, the newest time of
      "kept" and of "not kept". It would use the same module with another parent rule, which is the
      test that the interface below is the right size.
    **Shape**
    - **`swarm_watch`**, a process under the Session next to `swarm_gossip`. It owns the lease, the parent and
      the check that the asker may ask (the grant), the cadence of sending up (once a second, only
      when something changed), forgetting parts that went stale, and forgetting a neighbour whose
      path closed. It does not know what the parts mean. It is a process of its own so that the
      once-a-second work never queues behind the Response time's decisions, and the reverse.
    - **What a user gives it:** the topic, how to merge two parts (`swarm_fold` for delays, which moves
      next to the other wire modules and stays pure), when a part is stale, and how far a Device
      may be from the asker (the lateness allowed per hop).
    - **What a user calls:** `ask(Topic)` while it wants answers, `report(Topic,Part)` for its own
      part, `summary(Topic)` for what is merged below it (read directly from a table, like the
      graph), and it is told when a summary changes. The writer reads `summary` as one more
      observation instead of a special kind of entry, which removes `fold`, `listeners`, the slack
      and the freshness special cases from `swarm_observations`.
    - **Throttled promises.** "Say it when it changed, at most every N s" (`delays`, `rating`) is
      one function of `swarm_gossip`, not a timer in each user.
    - **Reading the group.** `ba_rating` should ask one function for what the group's delay is. The
      topic that carries it stays in one module.
    **After it,** `ba_response_time` asks, reports its batch, reads the summary and decides. The `watch`,
    `children`, `share` and `dirty` state and the fold and Watch timers leave it.
    **Nothing on the wire changes** (point 8): the topics `watch_delay` and `delays`, the `fold` frame
    and its fields stay as they are, so a Device before and after this change work together. It is
    a move, and its safety net is what exists: the unit tests, the Automatic calibration test that
    caught the rejected frames, the 12-Device counters (`response` sends must stay at zero) and the
    receive test for `fold`.
    **Open.** Whether one parent rule setting in the topic is enough for both the tree and the stream
    path; the saving in code is mostly in `swarm_observations`, not in the move, and is to be measured
    after it, not promised; `collect_answer:` should adopt it only if that makes `swarm_collection`
    shorter.
    **As built** (since 2026-12-25 in a process of its own, `ba_delay_watch`)**.** `swarm_watch` held the delay Watch next to the graph Watch (open point 4), in one process with one
    tick a second. It owns the lease and the parent (`watch`), the grant check, the Device's own part (`share`),
    the parts from below (`children`), forgetting stale ones, forgetting a neighbour whose path closed, sending
    up once a second only when something changed, and the writer's renewal (`want_delays/0`, renewed when half
    the lease is gone, as the graph's). `ba_response_time` now calls `swarm_watch:report/2` with its batch (up the
    parent, or flooded as `response` when there is none) and `want_delays/0` from its own tick, and is told a
    summary (`folded/2`, the writer only reads it) or a closed path (`forget_peer/1`); it no longer holds a
    Watch, a parent, children, a share or a fold timer, and has two timers fewer. `swarm_fold` owns what a delay
    summary needs to be judged: `slack/1` (a second a hop), `fresh/2` and `window/0` (12 s), which the Response
    time uses too. The wire is unchanged (`watch_delay`, `fold`, `response`, `delays`). A graph Watch's
    `reply_via` is the topic flag; the delay Watch still takes its parent from the `from` of the delivered
    record, which `swarm_watch` keeps; one place for both is open. Not moved: the `delays` throttle, `kept:` and
    `collect_answer:`.
12. **Cheaper greetings and collections (greeting built, collections not).** In a 24-Device Azure Session (134 links,
    11 neighbours each; two runs 13 minutes apart, counters since each Device started) 86% of the bytes
    received were duplicates. Two causes, in this order:
    1. **Collection requests flood.** `collect_request` is `now_only`, so it never uses the tree: about
       9 duplicates per first arrival, 63% of forwarded bytes in the first run, and it grew from 11.9 to
       30.7 MB between the runs (84% forwarded, none greeting). Each Device has seen about 230 requests,
       the cost of whoever polls the graph. The answer is point 4 (subscribe once, then updates), not
       a cheaper request.
    2. **A greeting sends everything to a neighbour that has it.** On a new path each side sends every
       record it still holds that is alive (`path_connected` in `swarm_gossip`), which is step 6 of joining.
       In an established Session the two sides nearly always hold the same records, so each discards the
       other's. In the same run 96 to 98% of the bytes of `publication`, `privileges` and `wish` were
       greetings, 47% of `kept` and 40% of `chat`, 5.8 MB of 24.3 MB sent. The tree cannot help: these
       records are rare per author, so it never settles, and a greeting is not forwarding anyway.
    **With 59 Devices** (7 more regions joined; 400 links, 13.6 neighbours each) greetings became the largest
    cost: 62.7 of 137.1 MB sent (46%, up from 5.8 MB), 88% of received bytes duplicates. The 266 new links
    added about 57 MB, roughly 0.21 MB per link, and most of it is chat: 71% of chat's 73.8 MB. A joiner
    gets the last hour of chat from each of its 13 neighbours, and each of them gets the joiner's.
    **Greeting by header.** The matching header already exists: `digest` is one 16-byte hash of what a
    Device holds (byte-identical signed packets, so equal hashes mean equal sets), `offer` lists
    16-byte fingerprints and `want` asks for the missing records, against 250 to 700 bytes a record.
    1. **Connect.** On a new path each side sends its `digest` and no records. Equal: nothing more is
       sent, which is the usual case for a link between two Devices that are up to date, about 60
       bytes sealed instead of 0.21 MB on average.
    2. **Differ.** The receiver that holds records answers with an `offer` (today's behaviour), and the
       one that lacks them asks. A joiner with nothing therefore asks for everything.
    3. **Ask in bulk (built).** The offer used to be one random window of 64 ids and a Device asked for
       at most 8 of them, so 200 records took about nine rounds (simulated; 24 for 400). Now a digest
       that differs is answered with up to four consecutive pages of 64 (256 records, a random stretch
       of that size beyond), the asker sends `want` frames of 8 ids (the size old Devices accept) for
       every missing id, and sends its digest again 1 s later while anything was missing. 200 records
       then take one round, 400 about three.
    4. **Older neighbour.** One that does not send a digest within 2 s of the path coming up (an older
       Device sends it only on its 10 s tick) still gets the full greeting, as today, 2 s late. An
       older Device that happens to send its tick digest in that window loses the full greeting and
       catches up through the slower repair loop; that is the one case that is worse than today.
    **What stays:** the greeting of `neighbour` records, the periodic `digest` (a missed record is still
    repaired) and the inventory rule: only `river`, retained, always-forwarded, not-`now_only` records
    can be fetched this way. Chat qualifies, with its one-hour lifetime.
    **Older Devices (point 8).** The frames `digest`, `offer`, `want` and `river` already exist, with the
    same limits (a `want` of 8 ids), so nothing on the wire changes and no new frame is needed. A
    Session of mixed versions works; the saving applies to links between newer Devices.
    **Effect.** A local 12-Device Session sent 0.55 MB of gossip in total, 0.06 MB of it greetings
    (earlier runs of the same test: 1.4 to 1.9 MB). Not measured on Azure, where the 59-Device run
    spent 62.7 MB (46%) on greetings, mostly chat; compare the `greeting` counters there after a
    redeploy. Chat is the part that matters most.
    **Checks.** Unit: equal digests send nothing after connect; a differing digest produces wants in
    chunks of 8 for every missing id; an id is asked for once within 2 s; a silent neighbour gets the
    full greeting after 2 s. Counters on a Session with joins: `greeting` bytes per family, and the
    time from the first link to holding every retained record (a joiner test).
    **Open.** Whether the periodic digest should also run when a path has been up a long time (it
    does now, one neighbour per tick); how many replays in flight a neighbour should allow per peer
    so one joiner cannot make a neighbour send thousands of datagrams at once; whether a joiner that
    holds nothing should take the offer from one neighbour only, as the order of connection makes
    nearly true anyway.
13. **Gossip lanes (built 2026-12-25).** The aim is fewer dependencies between the parts, not
    speed: a part can be changed, restarted or tested without the others. A lane holds what is about one
    subject, not one form of message: there is no lane for requests, since a request about the graph is on
    the Graph lane.
    **The Device lane** (`swarm_gossip`) is the main one. It carries the records of every lane: neighbour links,
    sealing, signatures, the records held, forwarding and repair. Its own subjects are those no other lane is
    about. An owner module declares for each of its topics how records travel, how long they live and how a
    value is checked (`gossip_topic`). The check is a pure function and runs on the Device lane, before a
    record is kept or forwarded; so does `gossip_handled`, which tells whether an open request still needs
    passing on. The owner's `gossip_event` runs on the owner's lane.
    **Every other lane** (`swarm_gossip_lane`) is a process with its own queue between the Device lane and the
    processes that do the work. The Device lane sends it a message and never waits. The queue to the outside is thus not the queue
    in which a worker gets this Device's own requests. A lane may name a worker it waits for: the stream
    lane gives `ba_stream_host` one record at a time, keeps only the newest revision of what waits, and drops
    what expired meanwhile. The other lanes hand over at once to processes that have their own queues.
    `gossip_lanes` in the application environment lists each lane, its worker and its owners:

    | Lane | Holds | Work done by |
    |---|---|---|
    | Device (main) | Neighbour searches and path setup, presence, bans, `kept:` observations, and reads of what a Device itself is: state, capabilities, logs | `swarm_gossip`, `swarm_membership`, `swarm_reads` |
    | Chat | Chat lines | `swarm_chat` |
    | Session | What everyone follows: rights and wishes for them, Response time and its delays, Session name, silence, the volume, calibration, requests to every Device to change its settings | `swarm_membership`, `ba_response_time`, `ba_delay_watch`, `avoin_calibration_results`, the Device Handler |
    | Streams | Publications, stream setup, rating | `ba_stream_host` |
    | Graph | Watches, collections and their answers, and reads of measured histories | `swarm_watch`, `swarm_collection`, `swarm_reads` |
    | Playback | Playback steps and results | `ba_playback_control` |

    **Bans stay on the Device lane**: they decide whom it hears at all, so they must hold before any lane.
    **Reads.** A read's topic has only an ID, so its value tells the lane (`gossip_lane`). An answer's topic
    has the same ID and no subject: answers go straight to `swarm_reads`, which knows what it asked.
    **Address.** The topic names the lane, and each Device hands the record to its own process for it. A
    published pid would change at every restart and tie Devices to each other's insides. A port for each
    lane would need its own ICE path to every neighbour.
    **Order.** None is promised, within a topic or between topics. A lane reads the records held when it
    decides, and decides again when they change.
    **Restart.** Lanes restart alone. A new one asks for the records without an end (`replay_lane`);
    requests, commands and reports are not repeated, and a wish is offered again only while it is open. A record its owner fails on is logged and left.
    **Nothing on the wire changed**, so a Device with lanes and one without work together.
    **Open.** A Device's rating uses the longest queue among the lanes; what waits inside the stream lane for a
    slow host is not counted there. Each Device records every lane's queue, with what waits inside it, and the queue of
    `swarm_membership`, which works for two lanes, beside its levels, and the Session report shows
    them (`swarm_gossip_owners:waiting/0`). Nothing bounds a lane that is flooded with records that are
    each their own.
