# Session rights and joining (dark Sessions)

A Device's identity, its privileges and live transport are separate. There is no
membership list and no presence list: in a dark Session a Device sees only the
Devices it bumps into and knows nothing about the rest. The model is defined in
the [terminology](TERMINOLOGY.md): Devices hold privileges; there are no roles.

## The invitation is the boundary (PLAN 4d, 2026-11-29)

Holding the Session's link is what lets a Device participate. Privileges are
conventions Devices keep, not checked by others:

- Creating a Session gives the creating Device `grant`, `on_air` and
  `ban`. A joining Device holds none of them.
- A Device asks for a privilege with a `wish:<privilege>` record; a `grant`
  holder answers about it with `privilege:<privilege>` (`held: true` gives,
  `held: false` declines or takes back). Every Device keeps both; the Device
  follows the newest answer about itself. A Device gives up its own directly.
  A `grant` holder's own request applies at once.
- A Device promises the privileges it holds (gossip topic `privileges`).
  Nobody verifies that promise: a listener plays any publication, and a
  Device follows a ban or a privilege change from any Device. Only a Device
  that holds, or once held, a privilege makes the record, so Devices without
  privileges add nothing however many there are.
- The Session name and Response time are Session records a `grant` holder
  writes (`session_name`, `response_setting`); the newest revision from any
  author stands. A Device with `on_air` but not `grant` asks a `grant` holder.

Accepted trade-off: anyone holding the link could ignore the conventions until
others react. Expiring links and other guards come later.

```erlang
On=ba_privileges:wire(on_air).
ok = ba_privileges:request(On).      %% ask; a grant holder's own request applies at once
ok = ba_privileges:give(Device,On).  %% a grant holder gives
ok = ba_privileges:take(Device,On).  %% a grant holder takes back; any Device may give up its own
ok = ba_session:ban(Device,true).    %% a ban holder bans; false unbans
ok = ba_session:forget(Device).      %% any Device forgets another here only
```

On the wire a privilege is its name. Every joined Device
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
{ok,_} = beamaudio:start().
ok = ba_join:create(<<"Evening session">>,[ReceptionURL],undefined).
{ok,Link} = ba_session:invite(null).
%% On a different Device:
ok = ba_join:join(Link).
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
encrypted. Earlier link formats are rejected.

### Joining: a join certificate

The invitation key is derived from the link's secret,
sha256("beamaudio-session-invitation-key/v1:" ‖ secret) as an Ed25519 seed. A
joining Device signs "beamaudio-session-join/v1:" ‖ Session ID ‖ its Device ID
with it; nobody needs to be online. Every gossip record and control request
carries that join certificate, and the receiver checks it against the public
invitation key.

Every Device advertises the Session mailbox,
sha256("beamaudio-session-mailbox/v1:" ‖ secret), on the link's Receptions.
Reception's lookup offers up to eight possible contacts for a search.
A Device uses one contact to spread its signed search, and keeps the others
as spares. Interested Devices address ICE callbacks to the searching Device.
The first mutually accepted neighbour lets it exchange Session gossip. The
default target of four adds redundancy, and one search lasts at most
20 seconds. The invitation certificate establishes authorization before
neighbour discovery so other Devices can find an isolated Device.
The current search, retry and connection deadlines are listed in
[operation timing](OPERATION_TIMING.md#neighbour-discovery).
Session records such as active publications spread by gossip (`ba_gossip`).
Device facts, presence and playback status stay on direct links. Each Device
keeps live facts about itself and its neighbours. The app lists Devices it
connected to during this run, including through media, with its own Device
shown separately. Former connections remain visible as disconnected. This
list lives in memory and starts empty on app restart.

### Leave and return

`ba_join:leave/0` disconnects only the local Device. Every Device saves its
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

## Forget, Ban and the Devices list (2026-12-02)

There is no Kick and no Kick everyone: joining takes one tap, so a kick
changed little. Take off air handles unwanted sound and Leave remains.

**Forget** is local and always allowed. `ba_session:forget/1` closes the
direct path to the Device and drops it from this run's memory; nothing is
sent. Neighbour repair then looks again, so a live Device may come back.
Forget exercises that repair.

**Ban** is a `ban` record about a Device's permanent ID (`banned: true`,
lifetime of the Session). `ba_session:ban/2` needs `ban` on the banning
Device (`ban_privilege_required` otherwise; a `grant` holder may request it
for itself first). The author keeps the record with its saved own records,
and others learn it from gossip and the greeting to a new neighbour. The
newest ban record about a Device from any author stands; `banned: false`
unbans. Every Device then refuses the banned Device's records, requests and
path setup, forgets it and leaves it out of the Devices list. The banned
Device leaves, gives up its privileges and clears its saved return intent.
A ban is not perfect: a new identity or a new Session link gets around it.
It keeps a perpetrator from coming straight back.

The Devices list shows the Devices that appeared during this run, never this
Device itself. Banned Devices appear apart (`banned` in the snapshot) so a
`ban` holder can Unban them. Before 2026-12-02 a Device saved its own
`kick_everyone`; it now holds `ban` in its place.

## Privilege requests

`ba_privileges:request/1` promises `wish:<privilege>` and returns `ok`: said,
not heard. A `grant` holder that hears it decides through `ba_requests` (its
On-air / Give and ban rights answer, settings key `rights_requests`):
Always gives the privilege, No answers `held: false`, Ask leaves it open for
its user. A wish is open while its Device does not hold the privilege and no
answer about it is newer than the wish; asking again reopens it. Open wishes
appear per Device in `requests`. An on-air Device without `grant` wishes for
a Session name or Response time the same way (`wish:session_name`,
`wish:response_setting`); a `grant` holder that hears it writes the setting.

## Device API

The shared local JSON API accepts `create_session`, `join_session`,
`leave_session`, `request_privilege` (`privilege`), `grant_privilege` and
`take_privilege` (`device`, `privilege`), `ban_device` (`device`, `banned`)
and `forget_device` (`device`). Privilege names are `grant`, `on_air` and
`ban`; the wire spellings are rejected as names. Frontends call this
API and do not own stored privileges. See [validation](PROGRESS.md) and [next
work](PLAN.md).
