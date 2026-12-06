# Operation timing and deadlines

This reference describes the current implementation, not a guarantee of how
quickly a Device or network will respond. A timeout is a maximum wait, not a
delay imposed on successful work. Times are milliseconds unless stated.
Configuration and code are authoritative; values whose original selection is
not explained in the code or design are marked **rationale unrecorded**.

## Neighbour discovery

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Search duration | 20 s | A search collects neighbours until the target is met or its deadline expires. The first accepted neighbour can be used immediately. The exact value's rationale is unrecorded. |
| Contact window | 2 s | A Reception contact gets a chance to connect or collect callbacks before another is tried; successful progress extends the window. Exact value's rationale is unrecorded. |
| Request repeat | 1 s | Repeat pending neighbour requests while the search is active. Exact value's rationale is unrecorded. |
| New search backoff | 5 s initially, doubling to 60 s | Avoid continuous searching below target; accepting a neighbour resets the backoff. Exact bounds' rationale is unrecorded. |
| Pending direct path | 12 s | Bounds a pending path attempt. Exact value's rationale is unrecorded. |
| Introduction spread | 250 ms | Spreads introduction forwarding; exact value's rationale is unrecorded. |
| Reception lookup | 3 s | Bounds one lookup response. Exact value's rationale is unrecorded. |
| Reception connection | 5 s DNS/connect/TLS; 10 s handshake | Bound connection setup; retries use exponential backoff from 500 ms to 10 s plus up to 250 ms jitter. See [Reception protocol](RECEPTION_PROTOCOL.md). |

Source: [neighbour discovery](../src/network/neighbours/ba_neighbours.erl),
[direct path](../src/network/neighbours/ba_direct_path.erl),
[gossip](../src/network/gossip/ba_gossip.erl), and
[Reception connection](../src/network/reception/ba_reception_connection.erl).

## Reads and graph collection

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Signed Device read | Retry once after 2.5 s; maximum 7 s | Bounds waiting for a signed capabilities or diagnostic answer. Exact values' rationale is unrecorded. A caller may use a shorter deadline. |
| One-shot collection | 2 s idle, 10 s maximum by default | Collect Session answers within a bounded window. Caller can set the maximum up to 120 s. Exact defaults' rationale is unrecorded. |
| Followed Monitor reports | On a connection change, at most once a second per Device, only while another Device follows | Reports go on the river and every Device keeps every Device's last one, so a Monitor starts from them and reaches Devices any number of hops away. Counters, measurements, meters and timestamps are not changes; a path that starts sending audio is. A 15 s lease ends following. |
| One-shot graph reports | Until every named neighbour has reported, else the configured maximum | Graph replies may arrive in bursts and span blocks, so an idle gap does not end the collection. No Device knows the whole Session, so it ends as soon as every Device named as a neighbour in the reports so far has reported too (in a connected Session, that is every Device); one that never reports keeps it open to the deadline. |

Source: [Device reads](../src/device/requests/ba_reads.erl) and
[collection](../src/device/requests/ba_quiescence.erl).

## Audio setup and teardown

| Timing | Current value | Purpose and evidence |
| --- | --- | --- |
| Feed request spacing | 500 ms | Spaces requests to neighbours; the listener seeks up to two upstream providers. See [Session streams](SESSION_STREAMS.md). |
| Feed search retry | 2 s | Repeats discovery while seeking a provider. Exact value's rationale is unrecorded. |
| Stream setup | 15 s | Stops a media worker that has not opened. Exact value's rationale is unrecorded. |
| Stream signalling repeat | 1 s | Repeats stream setup signalling until answered. Exact value's rationale is unrecorded. |
| Capture stop | Up to 2 s | Waits for the native engine to confirm capture stopped before withdrawing the publication. Exact value's rationale is unrecorded. |
| Native stream cleanup | Up to 1 s per disconnect or speaker-stop command | Bounds each native cleanup request; multiple commands can be necessary. Exact value's rationale is unrecorded. |
| Promise lapse | 45 s after an unanswered not-kept observation | Failure recovery for a suspected unkept promise. The code relates this to distributed Erlang's earliest node-down detection; it is not the normal off-air delay. |

Normal off-air propagation sends an updated publication as soon as the source
is withdrawn; receivers act when they receive it. Network delivery, queued
work and native commands can still delay teardown. Sources:
[audio receiver](../src/audio/streams/ba_audio_receiver.erl),
[media session](../src/audio/streams/ba_media_session.erl),
[capture](../src/audio/streams/ba_audio_capture.erl), and
[gossip](../src/network/gossip/ba_gossip.erl).

## Regression time limit

`./scripts/regress-test DEVICE_COUNT SECONDS` uses the supplied seconds for
the phase deadlines and playback wait. Each graph phase shares its limit
between local snapshots and the Monitor graph. The off-air command and teardown
check also share a limit. The limit is a test criterion, not a replacement for
the runtime timers above. See [regression usage](../tests/control/README.md).

## Candidates for measurement

Graph collection can only finish early on complete coverage when the caller
knows the expected Device IDs and every block of every expected report has
arrived. The general Monitor does not have an authoritative full membership
list; count alone can falsely declare completion. A bounded collection with an
explicit expected set is a candidate for the regression and other callers that
have that information. Measure signed read attempts, contact progress, off-air
delivery and native cleanup before changing their runtime deadlines.
