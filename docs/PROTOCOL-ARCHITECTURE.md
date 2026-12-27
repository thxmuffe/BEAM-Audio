# Protocol boundaries for cooperating Devices

Design proposal for review. The [existing protocol](PROTOCOLS.md), identifiers and Session behaviour remain in force. No new transport, negotiation messages or runtime dependencies are selected.

**Every Device should receive only the information it needs to perform its current responsibilities.** A Device can offer several services in several groups. Decide what to exchange for each service. Avoid a group-wide catalogue of Devices and capabilities.

## Terms

* **Group** describes the enduring association. It can go quiet and resume under the same identity. A saved invitation is a way back into it. No durable central roster is implied.
* **Swarm** describes the currently cooperating peers. A partition can temporarily leave several connected components. One Device has a partial view.
* **Session** remains the current API and UI term. Distinguish the group ID, a local period of participation and a particular peer connection in specifications. Do not rename wire fields or modules during extraction.
* **Protocol** specifies a conversation between roles. A **profile** describes a useful combination, such as a speaker. A **plugin** is a local implementation. A peer can implement the protocol in any language.

## Boundaries and ownership

| Responsibility | Owns | Existing starting point |
|---|---|---|
| Group participation | Invitation, membership intent, return, privileges, exclusions and independent simultaneous groups | ba_join, ba_sessions, ba_session |
| Discovery | Bounded contact samples and a return route for setup. Reception has no authority over group policy | ba_reception and services/reception |
| Peer connectivity | Connect to a Device, deliver bounded control data, report path generation, availability, overload and route changes | ba_direct_path, ExICE and ba_session_network |
| Protocol selection | Match compatible roles and versions on a link in one group. Apply local permission separately | Proposed. Start from topic ownership and [extensions](EXTENDING.md) |
| Communication | Signed objects, distribution, expiry, repair, requests and answers. Treat graph collection as an optional consumer | ba_gossip, ba_gossip_owners, [communication draft](COMMUNICATION.md) |
| Stream builder | Find providers, select routes, manage capacity, relay and standby policy, orchestrate media connection setup | src/streams, ba_stream_ice |
| Audio engine | Native sockets, media transport, packet timing, buffering, playback and correction | native/audio_engine |
| Audio processing | Native DSP, analysis and recording where supported. Only settings and bounded summaries cross into OTP | Native components supervised through src/audio |
| Timing and calibration | Erlang owns shared time, target response time and presentation policy. Calibration methods estimate corrections. Native code executes them | src/time, src/audio/calibration |
| Speaker layout | Physical pose of each output in a named coordinate system, independent of channel assignment | Existing placement and calibration features |

A Device may move or have several outputs. An estimate needs a frame, observation time and uncertainty. Keep precise position local by default. Locality can suggest candidates. Measured delay, loss, headroom and independent failure paths determine routes. Keep occasional links outside a local cluster. A measurement graph, control links and directed media feeds need not have the same edges.

## Protocol selection

The minimum common exchange must be possible before any optional capability is known. A new Device with only an invitation needs a way to locate a contact, establish a link, demonstrate membership and discover a compatible role. Keep that small. Negotiating how to help *other* Devices find peers can then be optional. Existing clients have no general negotiation exchange.

1. Establish an authenticated control path. Bind the peer's transport identity to the expected Device through the group protocol. A live path alone proves no rights.
2. Within the selected group, request or advertise a bounded list of relevant protocol IDs, supported versions and complementary roles. Never advertise unrelated memberships. Define deterministic selection and failure before adding wire messages.
3. For each match, track whether the peer offers the role, whether its link works and whether it is currently selected. A peer may supply audio, relay clock information and be an unused option for introductions simultaneously. Only a selected service receives its routine updates.
4. Check the existing privilege and consent rules when acting. Protocol support never grants privileges. A commercial plugin can implement an optional role without changing group admission. Installing code is a local action.
5. On reconnect, invalidate obsolete link decisions. Re-establish subscriptions and request missing current state. Preserve group rights and explicit return intent. Withdrawal of one service leaves other services alone.

For example, a small controller could support group participation, a property watch and volume commands. A speaker could accept those commands and subscribe to timed media. A lighting controller could subscribe to cues and the same clock. A warehouse tag could offer position and pickup status and request a transport service without any audio dependencies. A dispatch request with external consequences needs an idempotency key and acknowledgement policy. Replaying a state update must never dispatch another truck.

**Forwarding is a separate role.** Current unknown topics fail validation. Endpoint agreement cannot make an old intermediate Device forward new topics. Begin with directly connected peers. A future relay must explicitly support either the protocol or a bounded forwarding envelope with defined scope, lifetime and duplicate handling. Avoid one independent network stack per feature.

## Shared network service

A caller specifies a goal, group, scope, budget and completion condition. The network service finds suitable peers, reaches them and reports outcomes. It is an Erlang API over supervised Session processes. Keep independent queues and ownership. No single forwarding process should be on every path.

| Responsibility | What it provides |
|---|---|
| Reception | Introductions, setup delivery and renewable registration. Losing Reception must leave healthy peer links working. |
| Peer discovery and negotiation | Find relevant Devices and agree roles and versions. Only selected peers need to offer introductions. |
| Neighbour maintenance | Detect failures, refresh candidates, preserve diversity and replace poor links without unnecessarily interrupting service. |
| Routing and requests | Search beyond neighbours, compare available paths, deliver to selected recipients, collect replies and cancel work. Hide the traversal algorithm from callers. |

### First contract to review

These are operations, not proposed wire message names. Reuse [Publish, Request and Answer](COMMUNICATION.md) where possible.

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

Current [selection](../src/audio/calibration/ba_session_calibration.erl) takes at most eight participants including the starter from directly connected candidates. The [wire validator](../src/audio/calibration/ba_calibration_records.erl) also caps the list at eight and round messages are neighbour-only. Raising one constant cannot achieve this goal. Start with a silent readiness check. Review timing, participant roles, message size and compatibility before any audible test.

## Reorganization sequence

Review after each step. The first step is the only proposed immediate work.

1. **Specify and trace one request.** Follow an existing [read and reply](../src/session/gossip/ba_gossip_send.erl) over A–B–C. Document what happens if B leaves, the request expires or two replies arrive. Write down what the caller must know. Apply the same contract on paper to the 20-speaker case. Keep the existing wire format.
2. **Hide return routing.** Move one existing caller behind the contract without changing delivery. Today the first incoming hop is stored with a request. Keep that short-lived mechanism as the baseline. Compare it with a bidirectional stream to a known endpoint and, separately, a routed query implementation such as Zenoh. A direct stream still needs discovery and cannot by itself collect multiple replies. Measure state per outstanding request, bytes, expiry cleanup and success after link loss. Never retry a non-idempotent action blindly.
3. **Isolate connectivity and negotiate one role.** Separate link lifecycle from neighbour policy. Specify bootstrap, versions, refusal and older-peer behaviour with [CDDL](protocols/neighbour.cddl) and examples. Exercise an optional capability on one link before forwarding it. Compare Iroh with ExICE only at this boundary. Keep current Session identity and rights.
4. **Improve neighbour and route selection.** Use bounded exploration and accumulated path measurements beyond one hop. Prefer stable improvements and independent backup paths. Preserve outside contacts for partition recovery. Use HyParView and Plumtree as references. Migrate one gossip operation and one stream provider search independently. Compare with current first-available selection under the same conditions.
5. **Prove group operations.** Run the silent cinema case with indirect members, a missing speaker, duplicated replies and a changing route. Support mixed versions explicitly. Only then extend calibration planning and execution.
6. **Add spatial selection and visualization.** Start with a local 2D floor plan, explicit speaker assignments and position uncertainty. Evaluate Voronoi cells for coverage previews and Delaunay edges for nearby candidates. Expose points, polygons and edges in the same coordinate frame to the UI. Draw measured connectivity and actual stream routes separately. Keep manual assignments authoritative. Geometry alone cannot determine acoustic coverage or link quality.
7. **Scale Reception when evidence warrants it.** First restore the correct mailbox after owner restart, distinguish lookup and setup failover, and bound lookup and presence work. Compare NATS for inter-worker signalling only when splitting a single busy group across workers. Keep direct peer traffic independent.

## How to decide whether to reuse a library

Keep group policy and the service contract in BEAM Audio. Prefer an existing implementation behind a narrow boundary if it passes the same behaviour checks with less maintenance or a measurable performance gain. Keep the current implementation as the comparison until then. Include mobile packaging, licensing, observability and migration costs.

Compare identical network conditions and infrastructure budgets. Include a small room, the cinema, rapid growth, a slow peer, a partition and mass departure down to a handful of Devices. Track first usable peer, first current state, first live output, p99 delivery time alongside missing replies, traffic and memory per Device, and time for retained state, outstanding requests and retries to settle after departures. Test discovery throughput separately from playable joins. A hard-coded whole-group limit or mandatory full membership replication disqualifies a general routing backend. Local resource bounds are desirable.

No library adoption, protocol cutover, live trials or native audio changes are implied by this plan.
