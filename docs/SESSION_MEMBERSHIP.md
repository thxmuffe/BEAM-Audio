# Session rights and joining (dark Sessions)

A Device's identity, its privileges and live transport are separate. There is no
membership list and no presence list: in a dark Session a Device sees only the
Devices it bumps into and knows nothing about the rest. The model is defined in
the [terminology](TERMINOLOGY.md): Devices hold privileges; there are no roles.

## The invitation is the boundary (PLAN 4d, 2026-11-29)

Holding the Session's link is what lets a Device participate. Privileges are
conventions Devices keep, not checked by others:

- Creating a Session gives the creating Device `grant`, `on_air` and
  `kick_everyone`. A joining Device holds none of them.
- A Device asks for a privilege on the request board; a `grant` holder gives it
  with a `privilege` request (`held: true`), and takes it back the same way
  (`held: false`). A Device gives up its own directly. A `grant` holder's own
  request applies at once.
- A Device promises the privileges it holds (gossip topic `privileges`).
  Nobody verifies that promise: a listener plays any publication, and a
  Device follows a kick or a privilege change from any Device. Only a Device
  that holds, or once held, a privilege makes the record, so Devices without
  privileges add nothing however many there are.
- The Session name and Response time are Session records a `grant` holder
  writes (`session_name`, `response_setting`); the newest revision from any
  author stands. A Device with `on_air` but not `grant` asks a `grant` holder.

Accepted trade-off: anyone holding the link could ignore the conventions until
others react. Expiring links and other guards come later.

```erlang
On=ba_session_privileges:wire(on_air).
ok = ba_session_membership:request_privilege(On).      %% ask; a grant holder's own request applies at once
ok = ba_session_membership:grant_privilege(Device,On). %% a grant holder gives
ok = ba_session_membership:take_privilege(Device,On).  %% a grant holder takes back; any Device may give up its own
ok = ba_session_membership:revoke(Device).             %% kick: ask the Device to leave
```

On the wire `grant` is spelled `owner`, `on_air` is `stream_publish` and
`kick_everyone` is `end_session`; these constants are kept. Every joined Device
has the same default rights (`capabilities_read`, `stream_read`,
`stream_subscribe`). Sources other than the microphone need `on_air`, which
this Device checks for itself when registering a local Source. Microphone
contribution needs local consent only. No privilege can remotely turn on a
microphone or system capture.

Snapshots expose the local `privileges`, `grant_holders` (by their promises),
the present `participants`, each known Device's privileges and open `requests`
per Device.

## Create, join, leave and return

Supply a stable `BA_IDENTITY_SEED` and a private `BA_STATE_DIR`, then start an
unnamed VM:

```erlang
{ok,_} = ba_runtime:start().
ok = ba_session:create(<<"Evening session">>,[ReceptionURL],undefined).
{ok,Link} = ba_session_membership:invite(null).
%% On a different Device:
ok = ba_session:join(Link).
```

### The link

The creator writes the Session's link once; it never changes and every
participant shares the same one. It is `beamaudio://s/<ticket>` (v6, about 100
characters): base64url of the raw bytes version 6, creator key (32), nonce
(16), secret (16, 128-bit), then the Reception URLs separated by newlines,
omitted when the only one is the default. It has no signature and no name:
joiners learn the name from the `session_name` record and show "Session" until
they have it. The Session ID is the first 32 hex characters of
sha256(creator key ‖ nonce). The link is a bearer credential and is not
encrypted. v5 links still parse so saved Sessions keep loading.

### Joining: a join certificate

The invitation key is derived from the link's secret,
sha256("beamaudio-session-invitation-key/v1:" ‖ secret) as an Ed25519 seed. A
joining Device signs "beamaudio-session-join/v1:" ‖ Session ID ‖ its Device ID
with it; nobody needs to be online. Every gossip record and control request
carries that join certificate, and the receiver checks it against the public
invitation key.

Every Device advertises the Session mailbox,
sha256("beamaudio-session-mailbox/v1:" ‖ secret), on the link's Receptions.
Reception's lookup is a source of neighbours (a sticky random sample of at most
32), not membership. There is no Manager. Records spread by gossip
(`ba_session_gossip`); the Device list shows this Device and the Devices it has
encountered (at most 64).

### Leave and return

`ba_session:leave/0` disconnects only the local Device. Every Device saves its
privileges for each Session it has joined (`saved_sessions`, at most 32), so
they survive Leave and application shutdown. Gossip also saves this Device's
own lasting records (its promises and the Session settings it wrote) and puts
them back, signed as they were, when the Session starts again; a newer record
from anyone still wins. Joining the same link later therefore restores both at
once, even when nobody else is present. Live processes and clock mappings are
recreated, not restored from disk.

Devices keep their privileges when no `grant` holder is present. The last
synchronized clock can continue on an available on-air Device; read
[timing and limits](SESSION_TIME.md).

## Kick and Kick everyone

A kick is the `ended` request: the Device leaves, gives up its privileges and
clears its saved return intent. It may rejoin with the link at once, as a
Device without privileges. `revoke/1` kicks one Device; it needs `grant` or
`kick_everyone` on the kicking Device. `ba_session:kick_everyone/0` sends the
request to every Device this one can reach or has encountered, then this Device
leaves too; it needs `kick_everyone` (`kick_everyone_privilege_required`
otherwise; a `grant` holder can request it for itself first). Nothing is
ended: the link is permanent. There is no Ban and no removed list.

## Privilege requests

`request_privilege/1` posts a signed request on the Session's request board
(`ba_session_board`), carried as gossip records. It returns
`grant_holder_unavailable` only when this Device has no neighbour at all. A
`grant` holder decides each new request through `ba_device_request` (its
On-air / Give and kick rights answer, settings key `moderator_requests`):
Always gives the privilege, No posts a signed decline, Ask leaves it open. A
request closes when its Device promises the privilege or a decline arrives;
open requests appear per Device in `requests`. Entries expire after a day.

## Device API

The shared local JSON API accepts `create_session`, `join_session`,
`leave_session`, `kick_everyone`, `request_privilege` (`privilege`),
`grant_privilege` and `take_privilege` (`device`, `privilege`), and
`remove_device` (`device`). Privilege names are `grant`, `on_air` and
`kick_everyone`; the wire spellings are rejected as names. Frontends call this
API and do not own stored privileges. See [validation](PROGRESS.md) and [next
work](PLAN.md).
