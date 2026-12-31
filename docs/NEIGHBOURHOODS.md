# Application-defined neighbourhoods

Step 2 is opt-in. The [runtime API](../src/Swarm/README.md#runtime-neighbour-preferences)
orders spare contacts for repair. No new wire fields. Local avoidance is
always enforced, including when spare exchange is disabled.

An application describes useful relationships. Swarm discovers candidates
and decides when it can safely try them. Device retains control over what it
offers, accepts and discloses. A neighbour preference cannot grant a right,
start playback or require a peer to take on work.

For example, a Device in Helsinki might prefer five nearby Devices that
respond well and two reliable Devices willing to relay. A sixth Helsinki
contact should not displace its only independent connection to the rest of
the Swarm. A relay candidate need not be nearby. Audio still decides whom
to ask for a stream and whether to switch once it plays.

## Proposed application interface

One optional declaration per Device and Swarm, supplied by the embedding
application through Device configuration. Device passes the resolved data
to Swarm at startup. Standalone Swarm can take the same data directly.
No VM-wide preference, application callback in the Session loop or lookup of
Audio modules from Swarm. The host chooses one declaration where several
components coexist. Leave automatic merging out of the first implementation.

```erlang
%% BEAM Audio, illustrated at the default target of seven
neighbourhoods() ->
    [#{name => nearby, count => 5, prefer => [proximity, responsiveness]},
     #{name => relay,  count => 2, prefer => [capacity, reliability]}].
```

```erlang
%% A warehouse Device with a target of four
neighbourhoods() ->
    [#{name => nearby, count => 3, prefer => [proximity]},
     #{name => pickup, count => 1, requires => [pickup],
       prefer => [responsiveness]}].
```

Names are local labels. A relationship may serve multiple purposes over one
connection. Counts are preferences within the ordinary outgoing target.
For a smaller Audio target reserve one relay preference when possible and
use the balance for nearby peers. Count distinct Devices once, fill the
scarcer role first and return unused places to ordinary selection. An
unconfirmed required capability does not qualify for that role. The same
peer can still be an ordinary neighbour. Spare incoming capacity and the
existing outside link remain under Swarm control.

The application names qualities, never unicast, multicast, IP addresses,
ports, ICE or link backends. A physical neighbour can be slow. A faraway
Device can be an excellent relay. Only the transport needs to know how to
reach either one.

## Evidence and location

Use recent local evidence to defer busy or repeatedly unresponsive peers
before ranking. Within each role compare preferences in order using coarse
bands. For example, among equally near peers prefer the responsive one.
Keep ties stable. Give unknown contacts an opportunity through random
sampling. If there is no useful evidence, retain the current ordering.
Never interpret silence as a refusal or a low load rating as a promise of
relay capacity. Keep willingness, observed performance and available
capacity distinct. A peer can decline when asked.

Proposed local Device state, independent of any particular speaker or stream:

```erlang
#{position => #{latitude => 60.1699, longitude => 24.9384,
                altitude => 12.5, accuracy_m => 8, source => estimated},
  orientation => #{heading => 0, pitch => 0, roll => 0, source => default}}.
```

Latitude and longitude are WGS 84 degrees. Altitude is optional, in metres
above the WGS 84 ellipsoid. Use vertical separation only when both heights
have compatible references and useful accuracy. Heading is clockwise in
degrees from true north. Devices face north and level by default. Orientation
does not affect the first ranking experiment. Position defaults to unknown.
Track observation age separately. Overlapping uncertainty should produce
ties. A room calibration in local coordinates needs a shared frame before
comparison. Never substitute network locality for physical distance.

Keep precise coordinates local by default. First use synthetic positions
in replay. Later compare consented coarse regions or distance bands before
considering any exchange of coordinates. Limit disclosure to its purpose
and audience. No assumption that position or a recommendation may be
forwarded to others.

## What already exists and what to simplify

| Today | Proposed change |
| --- | --- |
| [swarm_neighbours](../src/Swarm/session/swarm_neighbours.erl) runs search, introductions, probes and admission. [swarm_neighbour_policy](../src/Swarm/session/swarm_neighbour_policy.erl) orders failed contacts last and offers ready contacts in order. | Insert ranking within eligible candidates. Keep failure ordering, join diversity, deadlines and admission in one place. |
| [swarm_spares](../src/Swarm/session/swarm_spares.erl) optionally retains 30 contacts for two minutes, sends up to five IDs every 10–15 seconds and tries up to two spares on repair. | Share the list, expiry, exclusions, timer and message. Vary selection only. No second neighbour manager. |
| [swarm_peer_metrics](../src/Swarm/session/swarm_peer_metrics.erl) samples local health, route and reported availability. [swarm_topology](../src/Swarm/session/swarm_topology.erl) already ranks stably and discounts old evidence. | Reuse both. A reply time includes processing. Local route evidence says nothing definite about coordinates. Avoid a universal peer score. |
| [swarm_outside_link](../src/Swarm/session/swarm_outside_link.erl) separately seeks a random contact through Reception. | Protect this independent opportunity for connectivity. Neither relay quality nor proximity guarantees diversity. |
| [Audio endpoints](../src/Audio/playback/reports/ba_audio_endpoints.erl) report a null location. [Audio routing](../src/Audio/streams/ba_stream_routing.erl) chooses providers. | Give Device one optional physical description. Keep endpoint placement, playback and provider switching in Audio. |

The most useful simplification is a single pure selection operation over a
bounded list. For example, `rank(Base, Candidates, Preferences)` returns
ordered candidates. The caller supplies immutable observations, the eligible
set and the budget. It owns timers and effects. The same function can rank
for self or for another Device when sufficient shareable evidence exists.
A recommendation remains a hint. Never treat the sender's latency to a
candidate as the recipient's latency.

## Running the offline comparison

Run `rebar3 eunit --module=swarm_neighbour_replay_tests,swarm_spares_tests`.
The [ranker](../src/Swarm/session/swarm_tman.erl) is shared with live repair. The control is the actual contact queue from
`swarm_neighbour_policy:contacts/3`. The replay reorders only contacts outside
the failure cooldown and runs the same policy for probes. Neither branch
runs a live exchange.

For this experiment the base supplies a map of peer IDs to synthetic distance
bands, smaller first. Overlapping uncertainty can be represented by the same
band. Capacity and reliability are synthetic bands, larger first. Reply times
use provisional 25 ms bands. The role with the fewest eligible candidates per
requested place goes first, with declaration order breaking ties. Applicants
without role evidence stay in the ordinary pool. Counts are positive and
describe desired places in the replay. Live repair allocates existing healthy neighbours first and ranks spares
for the remaining places. Counts do not change the search target.

## One ranker for three decisions

* **Formation (opt-in).** Rank eligible contacts before choosing the
  initial roots. At target seven retain three branches with callback quotas
  2, 1 and 1. Leave the remaining contacts in control order. With no
  evidence keep the entire order. The [cold join comparison](SWARM-COMPARISON.md#initial-formation)
  uses no supplied hints. See the [proximity trial](SWARM-COMPARISON.md#application-proximity-at-join). Never wait for scores.
* **Repair (opt-in).** Rank spare contacts for vacancies. The
  [three-way comparison](SWARM-COMPARISON.md#repair-with-and-without-ranking)
  found no usable evidence in this workload. Recipient recommendations are now optional.
* **Ongoing optimization (read-only).** For a full, idle neighbourhood
  with observation enabled, compare located incumbents except the outside
  link with local contacts outside the active set. Skip blocked or deferred
  alternatives. Rank up to three strictly closer alternatives for one incumbent per local read.
  No connection changes. [Silent observations](SWARM-COMPARISON.md#ongoing-proximity-observations)
  do not test provider protection. Require application input about in-use
  links before considering any live swap.

## Implementation and decision points

1. **Replay ranking locally (implemented in tests).** Follow [T-Man's ranking model](https://www.cs.unibo.it/~babaoglu/courses/cas06-07/papers/pdf/tman.pdf).
   Extend [neighbour replay](../tests/Swarm/unit/swarm_neighbour_replay_tests.erl)
   with the same candidates for current and proposed selection. Cover two
   cities, nearby busy Devices, missing positions, scarce relays, ties and
   no declaration. Verify unchanged control decisions and independent Devices
   in one VM. No network activity or new messages.
2. **Repair (implemented and compared locally).** Let each Device change roles,
   proximity bands and preferred IDs in a running Swarm. Reset experiments
   without dropping connections. Forget closes the direct link and saves a
   local avoidance until explicitly allowed or the saved Swarm is forgotten.
   Apply avoidance to both directions independently of ranking and keep
   indirect communication available. Pass per-Device preferences through
   the existing startup configuration. With the experiment enabled, order
   eligible spares for the existing two attempts. Do not delay a join to
   collect evidence. Compare with exchange off and random exchange on. If
   most spare IDs have unknown evidence, record that before adding fields.
3. **Recommend for the recipient (opt-in).** Inspired by [Vicinity](https://www.distributed-systems.net/my-data/papers/2007c.cpe.pdf),
   use the last sample sent and received per neighbour for 60 seconds as a
   clue to which IDs it may know. Discard history on disconnect. For two
   live places defer busy or repeatedly missed peers, favour unfamiliar
   IDs and then fresh availability or recent contact. Keep one random live
   pick and fill to five with shuffled spares, unfamiliar first.
   A receiver uses the first ID only to break ties in its own repair ranking.
   Random legacy samples work unchanged. Recipient preferences remain private.
   No extra reads or wire fields. Sharing preferences or candidate facts
   would need a separate negotiated protocol.
4. **Consider changing a full neighbourhood only after repair works.**
   [Offline four-party swaps](SWARM-COMPARISON.md#four-party-swaps) improve
   locality without costing anyone a link, but only if each participant may
   hold one temporary extra link during setup.
   Repair alone cannot improve a stable full view. Study [X-BOT](https://asc.di.fct.unl.pt/~jleitao/pdf/X-BOT.pdf)
   before trying one coordinated replacement at a time. Require sustained
   improvement, protect the outside link and in-use relationships, establish
   the alternative first and keep the original on refusal or failure.
5. **Decide what to keep.** Replay identical candidate and failure sequences,
   then compare local Sessions with the same target, exchange budget and
   workload. Measure useful neighbours per role, connected groups, recovery
   time, churn, Reception calls, bytes per Device and fixed-roster read
   coverage and latency. Include missing evidence and mixed versions.
   Reject improvements that isolate cities or overload popular relays.
   Keep the default until larger trials justify changing it. Remove redundant
   selection logic only after equivalent behaviour is demonstrated.

Keep read recovery, proxy collection, media routing and the Iroh comparison
independent. Better neighbours may simplify them later. Measure that
separately before deleting any fallback.

## Public sticky labels

The [base enum](../src/Swarm/session/swarm_sticky_labels.erl) covers the two
existing peer observations. The Device API method `sticky_labels` lists them.

| Value | Meaning | Effect |
| --- | --- | --- |
| `recommended` | First contact in a neighbour’s spare sample | A weak T-Man repair tie-breaker for 60 seconds. Older senders may pick randomly. |
| `needs_attention` | A neighbour noticed trouble with the stream | The existing `closer` message prompts five minutes of observation. No ranking penalty. |

Only the vocabulary is globally discoverable. These observations stay in
their existing exchanges. No public history, new broadcast or disk store.
Self-ratings, local timeouts, role preferences and private exclusions are separate.

## Separate experiment — carrying labels between peers

Could a Device carry recent observations made by its peers, like stamps
in a passport? Labels exist **only in memory during the current Swarm
runtime**. Discard them on shutdown. Never write them to disk, including
settings, checkpoints, logs, traces and report exports. Test this offline before specifying a protocol. Forget and
Avoid are private choices and never produce ratings. A deliberate test
separation says nothing about either Device's performance.

Compare local observations alone with a small expiring set of independently
attributed observations carried by the subject. Record the responsibility,
conditions, sample size, successes and misses over a stated window. For
example, a good relay may be a slow inspector. Treat one reporter's repeats
as updates, cap its influence and expire old evidence. A carrier can omit
reports. A signature identifies the reporter without proving the observation.
Missing history is unknown. Do not publish a travel history or coordinates.

Replay a healthy population, universal congestion, recovery, new arrivals,
selective omission and conflicting reports. Rank relatively among eligible
peers. Even the lowest ranked can fill a vacancy when everyone is struggling.
Compare connectivity, recovery, unfair concentration, bytes and storage
against local evidence alone. Keep admission, permissions, bans and explicit
avoidance independent. No labels are exchanged today.
