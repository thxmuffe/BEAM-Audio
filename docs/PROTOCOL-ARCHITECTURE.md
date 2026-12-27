# Swarm and BEAM Audio architecture

See the [proposed Swarm interface and Erlang examples](SWARM.md) and [extraction plan](PLAN.md#extracting-swarm).

The [first peer read](SWARM-READ.md) is implemented. The remaining boundaries are proposed. The [existing protocol](PROTOCOLS.md), identifiers and Session behaviour remain in force. No new transport, negotiation messages or runtime dependencies are selected.

**Every Device should receive only the information it needs to perform its current responsibilities.** A Device can offer several services in several swarms. Decide what to exchange for each service. Avoid a swarm-wide catalogue of Devices and capabilities.

## Terms

* **Device** is the physical or virtual machine. It can participate in several swarms.
* **Swarm** is the whole peer-to-peer network identified by an invitation. Its identity survives a quiet period. Each participant sees only part of it.
* **Peer** is a Device participating in a particular swarm.
* **Group** selects peers within one swarm by a relationship or criteria. Neighbours are one such group. A snapshot fixes the selected identities.
* **Session** is an audio activity using a swarm. Current code and wire fields still use Session for some network concepts. Preserve compatibility while extracting them.
* **Protocol** specifies a conversation between roles. A **profile** describes a useful combination, such as a speaker. A **plugin** is a local implementation. A peer can implement the protocol in any language.

## Boundaries and ownership

| Responsibility | Owns | Existing starting point |
|---|---|---|
| Swarm participation | Invitation, membership intent, return, privileges, exclusions and independent simultaneous groups | ba_join, ba_sessions, ba_session |
| Discovery | Bounded contact samples and a return route for setup. Reception has no authority over swarm policy | ba_reception and services/reception |
| Peer connectivity | Connect to a Device, deliver bounded control data, report path generation, availability, overload and route changes | swarm_direct_path, ExICE and swarm_network_events |
| Protocol selection | Match compatible roles and versions on a link in one swarm. Apply local permission separately | Proposed. Start from topic ownership and [extensions](EXTENDING.md) |
| Communication | Signed objects, distribution, expiry, repair, requests and answers. Treat graph collection as an optional consumer | ba_gossip, ba_gossip_owners, [communication draft](COMMUNICATION.md) |
| Stream builder | Find providers, select routes, manage capacity, relay and standby policy, orchestrate media connection setup | Audio_src/streams, ba_stream_ice |
| Audio engine | Native sockets, media transport, packet timing, buffering, playback and correction | Audio_src/native/audio_engine |
| Audio processing | Native DSP, analysis and recording where supported. Only settings and bounded summaries cross into OTP | Native components supervised through Audio_src |
| Timing and calibration | Erlang owns shared time, target response time and presentation policy. Calibration methods estimate corrections. Native code executes them | Swarm_src/time, Audio_src/calibration |
| Speaker layout | Physical pose of each output in a named coordinate system, independent of channel assignment | Existing placement and calibration features |

A Device may move or have several outputs. An estimate needs a frame, observation time and uncertainty. Keep precise position local by default. Locality can suggest candidates. Measured delay, loss, headroom and independent failure paths determine routes. Keep occasional links outside a local cluster. A measurement graph, control links and directed media feeds need not have the same edges.

## Protocol selection

The minimum common exchange must be possible before any optional capability is known. A new Device with only an invitation needs a way to locate a contact, establish a link, demonstrate membership and discover a compatible role. Keep that small. Negotiating how to help *other* Devices find peers can then be optional. Existing clients have no general negotiation exchange.

1. Establish an authenticated control path. Bind the peer's transport identity to the expected Device through the swarm protocol. A live path alone proves no rights.
2. Within the selected swarm, request or advertise a bounded list of relevant protocol IDs, supported versions and complementary roles. Never advertise unrelated memberships. Define deterministic selection and failure before adding wire messages.
3. For each match, track whether the peer offers the role, whether its link works and whether it is currently selected. A peer may supply audio, relay clock information and be an unused option for introductions simultaneously. Only a selected service receives its routine updates.
4. Check the existing privilege and consent rules when acting. Protocol support never grants privileges. A commercial plugin can implement an optional role without changing swarm admission. Installing code is a local action.
5. On reconnect, invalidate obsolete link decisions. Re-establish subscriptions and request missing current state. Preserve swarm rights and explicit return intent. Withdrawal of one service leaves other services alone.

For example, a small controller could support swarm participation, a property watch and volume commands. A speaker could accept those commands and subscribe to timed media. A lighting controller could subscribe to cues and the same clock. A warehouse tag could offer position and pickup status and request a transport service without any audio dependencies. A dispatch request with external consequences needs an idempotency key and acknowledgement policy. Replaying a state update must never dispatch another truck.

**Forwarding is a separate role.** Current unknown topics fail validation. Endpoint agreement cannot make an old intermediate Device forward new topics. Begin with directly connected peers. A future relay must explicitly support either the protocol or a bounded forwarding envelope with defined scope, lifetime and duplicate handling. Avoid one independent network stack per feature.

## Shared network service

A caller specifies a goal, group, scope, budget and completion condition. The network service finds suitable peers, reaches them and reports outcomes. It is an Erlang API over supervised processes scoped to each swarm. Keep independent queues and ownership. No single forwarding process should be on every path.

| Responsibility | What it provides |
|---|---|
| Reception | Introductions, setup delivery and renewable registration. Losing Reception must leave healthy peer links working. |
| Peer discovery and negotiation | Find relevant Devices and agree roles and versions. Only selected peers need to offer introductions. |
| Neighbour maintenance | Detect failures, refresh candidates, preserve diversity and replace poor links without unnecessarily interrupting service. |
| Routing and requests | Search beyond neighbours, compare available paths, deliver to selected recipients, collect replies and cancel work. Hide the traversal algorithm from callers. |

### First contract to review

These are operations, not proposed wire message names. Reuse [existing signed records](COMMUNICATION.md) where possible.

| Caller goal | Service responsibility | Caller responsibility |
|---|---|---|
| Find providers or a named set of Devices | Bounded search, duplicate suppression, version matching, partial results and expiry | Define eligibility, desired number and deadline |
| Reach a provider | Return a usable connection or route with freshness, cost, uncertainty and failure information. Report changes. | Choose acceptable delay, capacity and redundancy requirements |
| Publish or request work | Distribute within scope. Enforce expiry, traffic limits and cancellation. Supply verified origin and an opaque reply handle. | Own payload semantics, permission, deduplication of external effects and response contents |
| Watch changes | Renew a bounded subscription and signal gaps or loss of coverage | Decide when to refresh, resume or stop |

Preserve a minimal direct-link exchange for discovery and negotiation. It must work before routed gossip exists. Gossip uses the service for forwarding, repair and replies. Handlers should never implement the walk or retain a next hop themselves. Graph collection is an optional client. Normal operation must not require collecting the graph.

The stream builder requests candidate providers and alternative paths through Erlang. The native engine can report a need or a failed path through its existing control interface. OTP supplies connection decisions and setup metadata. Audio stays native. No callback waits for a network search. Stream-specific timing, capacity, loop prevention and failover remain with the stream builder and engine.

### The first concrete use case

A controller requests all 20 assigned left-surround speakers in a cinema, including speakers beyond its neighbours. Use the same selection when starting from any authorized controller. Return ready, declined and unanswered members separately. If only 19 are ready, show which is missing and defer the round by default. This is a proposed calibration policy. The network must never infer complete coverage from silence. An open search with no known membership can only report the responses it obtained.

Freeze a versioned participant set for the round. Address it through bounded messages, independent of neighbour count. Distinguish readiness from scheduling and measured acoustic success. A route change must not repeat a sweep. Support larger sets by paging membership and coordinating subsets where the calibration method allows it. Document any method-specific limits separately.

Current [selection](../Audio_src/calibration/ba_session_calibration.erl) takes at most eight participants including the starter from directly connected candidates. The [wire validator](../Audio_src/calibration/ba_calibration_records.erl) also caps the list at eight and round messages are neighbour-only. Raising one constant cannot achieve this goal. Start with a silent readiness check. Review timing, participant roles, message size and compatibility before any audible test.

## Extraction boundary

Swarm owns participation, peer discovery, protocol negotiation, connectivity,
generic distribution, request routing and group selection. BEAM Audio supplies
audio roles, permission decisions, stream construction, clock policy, calibration
and layout. AVOIN supplies product behaviour and UI. A Swarm-only consumer
must be able to start without any audio worker, codec or product source.

Use module names that identify the owning component. Begin with `swarm` and
`swarm_group` at the public boundary. Keep current `ba_*` names while they
serve existing callers. Move responsibilities incrementally using the
[extraction sequence](PLAN.md#extracting-swarm). Keep the existing two repositories.

## How to decide whether to reuse a library

Keep swarm policy and the service contract in BEAM Audio. Prefer an existing implementation behind a narrow boundary if it passes the same behaviour checks with less maintenance or a measurable performance gain. Keep the current implementation as the comparison until then. Include mobile packaging, licensing, observability and migration costs.

Compare identical network conditions and infrastructure budgets. Include a small room, the cinema, rapid growth, a slow peer, a partition and mass departure down to a handful of Devices. Track first usable peer, first current state, first live output, p99 delivery time alongside missing replies, traffic and memory per Device, and time for retained state, outstanding requests and retries to settle after departures. Test discovery throughput separately from playable joins. A hard-coded whole-swarm limit or mandatory full membership replication disqualifies a general routing backend. Local resource bounds are desirable.

No library adoption, protocol cutover, live trials or native audio changes are implied by this plan.
