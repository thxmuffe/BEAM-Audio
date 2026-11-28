# Session checks

Every check here runs disposable Devices: a temporary state directory, a fresh
identity, no product app and no audio hardware. They exit when done. Run them
from the BEAM-Audio root after `rebar3 compile` in `src/control`, and after
`bash src/Tools/CLI/build.sh` for the CLI checks. Unless stated otherwise, they
start their own local Reception (`../ReceptionDesk/local_reception.py`).

Devices exchange everything as gossip: promises (what a Device says about
itself) and observations (what it saw), signed records sent directly between
Devices once an ICE path exists. Reception only lets a Device into the gossip:
first contact and path setup. See [TERMINOLOGY](../../docs/TERMINOLOGY.md) and
[PLAN 4b–4c](../../docs/PLAN.md).

## Erlang probe checks

These drive `ba_session_control_probe.erl`, one probe per Device runtime, through
JSON lines on stdin and stdout.

| Check | What it proves |
| --- | --- |
| `session-control-smoke.py` | Over the public Reception (`--url` for another): Device promises are gossiped on a direct ICE path, signed requests are verified, links are authorized, forged, replayed and malformed packets are refused |
| `session-membership-smoke.py` | A shared invitation admits several Devices across two Receptions; Leave and rejoin; explicit grants; a Reception failure does not reach Devices; a removed Device returns by invitation; Kick everyone removes every Device |
| `session-peer-admission-smoke.py` | Admission without a hub: the creator delegates `grant` and goes offline, and a newcomer accepts the delegated policy through its certificate chain |
| `session-privileges-smoke.py` | Requested and granted privileges, a shared `grant`, the creator's return, giving up `grant`, Kick everyone needs `kick_everyone`; an acquired clock continues with no `grant` holder online |
| `session-restart-smoke.py` | Restart keeps the Device identity and returns to the Session; Forget stays forgotten; an explicit Join restores it |
| `session-reconnect-smoke.py` | App-style startup restores the saved Session; a Device removed while closed returns by its link; Leave clears the return |
| `parallel-sessions-smoke.py` | Two Sessions at once on one Device identity and one Reception connection; chat isolation; both restore after restart |
| `device-label-smoke.py` | Two handlers on the same named hardware get distinct Device labels |
| `crash-chat-smoke.py` | A supervised crash summary reaches a peer's chat without exception data; the Device stays in the Session |

## Public CLI checks

These use only the `beam-audio` CLI, the same way an agent diagnoses a real
Session ([CLI guide](../../src/Tools/CLI/README.md)). The CLI keeps user settings
and state like an app does. `cli-session-smoke.py` therefore gives its test
Devices Inspect consent through their own settings files, as a user would.

| Check | What it proves |
| --- | --- |
| `cli-smoke.py` | Two idle CLI Devices start, report and stop independently |
| `cli-api-smoke.py` | Generic `call device`: method discovery, JSON and stdin arguments, Session routing, errors |
| `cli-config-smoke.py` | Settings survive restarts in the shared settings file; undo history lasts only while the Device runs |
| `cli-session-smoke.py` | Create, invite and join; shared readiness; scoped Inspect with consent from user settings; a monitor (an Inspector) sees both Devices |
| `cli-session-memory-smoke.py` | Restart returns to the Session; Forget and explicit Join; the monitor's remembered Session |
| `session-kick-smoke.py` | A `kick_everyone` holder kicks Devices, including the `grant` holder, but cannot change privileges; a Device without it is refused |
| `desktop-web-instances-smoke.py` | Two web Devices get distinct identities and ports and stop independently |

`naming-check.py` checks that project-owned text uses current names.

## What these do not show

They carry no audio. Audio engine timing is covered by
`tests/macOS/audio-engine-sync.escript`, and SRTP by `tests/transport/`.
Clock checks use the system clock reference and fast sampling, which is software
timing evidence, not speaker alignment. Same-host runs do not show Internet path
asymmetry, NAT traversal beyond the local host, or behaviour under load.
