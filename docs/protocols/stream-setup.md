# Stream setup

How a listener gets a stream from a publisher, directly or through relays.
Code: [ba_stream_host](../../Audio_src/streams/ba_stream_host.erl) (state),
[ba_stream_routing](../../Audio_src/streams/ba_stream_routing.erl) (decides),
[ba_stream_builder](../../Audio_src/streams/ba_stream_builder.erl) (sets up and
tears down), [ba_stream_format](../../Audio_src/streams/ba_stream_format.erl)
(records).

## Optional optimization

The Session's ba_streams_sup supervises one ba_stream_host for all streams.
Routes are data in that host. [ba_stream_route](../../Audio_src/streams/ba_stream_route.erl)
validates paths and tracks primary and held connections for one publication.
[ba_stream_routing_optimizer](../../Audio_src/streams/ba_stream_routing_optimizer.erl)
can suggest holding a redundant input when another input delivers 16
consecutive packets first and on time within 250 ms. This applies only to
concurrent inputs. Ordinary subscriptions explicitly select a held standby.

Set the ba_device application environment key `stream_routing_optimizer`
to `false` or omit the module to skip those suggestions. Discovery, standby
promotion, retries and reopening held inputs still work.

## Words

- **Publication:** what a Device offers, one record per source.
- **Subscription:** this Device wants a publication.
- **Connection:** one stream from one neighbour to this Device. A
  subscription has one playing connection and up to one held standby.
- **Provider:** the Device serving a connection. It feeds from its own source
  or, as a relay, from its own subscription. The listener's steps are the same
  either way.

## Steps

1. **Publish.** The publisher promises `publication:<source>` on the river:
   on air with an offer, or off air (`null`). The newest revision stands.
2. **Subscribe.** A listener that wants it (the on-air broadcast, by
   default) opens a subscription in the host.
3. **Seek** (routing). The listener sends `seek:<source>` to up to 4
   neighbours. Each forwards it to its own neighbours, at most 4 hops. Requests
   are 500 ms apart; a search repeats every 2 s until it has a feed.
4. **Feed.** A Device that has the stream, or can reach it, answers
   `feed:<source>`, saying whether it is confirmed and naming the path the
   audio takes. A path through the listener itself is never used.
5. **Choose** (routing). From the confirmed feeds routing picks a
   playing connection and a standby. A Device that refused or timed out is
   asked last for 10 s.
6. **Listen** (builder). The listener sends `listen:<source>` to that
   neighbour: the publication it wants, the attempt, an ephemeral key and its
   engine's ICE description. It resends every second until answered.
7. **Answer** (builder, provider side). The neighbour answers
   `stream:<source>`: its ICE description, the stream key wrapped for this
   attempt, SSRC, rate and position. Or it refuses, saying why (full, no
   source). A repeated `listen:` gets the same answer.
8. **Media.** Both engines connect over ICE and the audio flows (stereo FLAC
   over SRTP). Erlang never touches it. The host announces the connection's
   state: opening, active or closed.
9. **Standby.** A standby is set up the same way but held: the listener
   tells its provider with `flow:` (or `observation:` for duplicates) to hold
   or resume, so a standby costs little until needed.

| Who | Sends | To | How |
| --- | --- | --- | --- |
| Publisher | `publication:` | everyone | river |
| Listener | `seek:` | neighbours, up to 4 hops | path |
| Any Device with a feed | `feed:` | the seeker | path |
| Listener | `listen:` | its chosen neighbour | path, resent each second |
| Provider | `stream:` | the listener | path |
| Listener | `flow:` / `observation:` | its provider | path |

## Ending

- **Off air.** The publisher promises `null`; listeners close at once.
- **Listener stops.** It sends `listen:` `null`; the provider closes its side.
- **A connection fails** (ICE fails, the worker stops): the standby becomes
  the playing connection. Without one, the subscription opens again from step
  3.
- **Unkept promise.** A listener that cannot open a publication says so
  (`kept:publication:`). If the publisher doesn't answer within 45 s, its offer lapses.

## Rules

- Nothing repairs a lost setup message; resending does.
- A new attempt is a new ICE connection. The same attempt may add candidates
  or restart ICE.
- Calls inside the Device go one way: host → routing → builder.
