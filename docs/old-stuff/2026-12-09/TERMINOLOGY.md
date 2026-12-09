# Current terminology

| Term | Meaning |
| --- | --- |
| Device | One identity and its local runtime; UI placement gives no privilege |
| Session | The collaboration namespace of an invitation |
| Reception | Authentication, introduction and opaque setup routing service |
| Inspector / Monitor | An ordinary Device used for explicit diagnostics |
| Privilege | A Session convention a Device promises to follow |
| grant | Give/take privileges and choose Session settings |
| on_air | Permission for system-audio publication; ON AIR is the current state |
| Kick | Leave requested by another Device; joining works unless banned |
| Ban | A live gossip decision peers check to refuse a joining Device |
| kick_everyone | Privilege for asking every Device to leave |
| Consent | This Device user's permission for local resources |
| Source / publication | Published audio descriptor and its incarnation |
| Subscription | Intent to receive a Source, separate from a connection attempt |
| Media Session | Temporary native media transport under Erlang control |
| Response time | Shared delay added to the source timeline for playback |
| Clock mapping | Explicit relation between sample positions and presentation time |
| Graph collection | Fresh bounded observations, not retained Session history |

Signed records describe promises about self and observations about another
Device or the Session. Their topic defines scope, routing and lifetime.
Not every record is forwarded or retained. Chat and diagnostics are not an
application-wide durable event log.

Core names: ba_device (OTP application), beamaudio (entry/CLI), ba_* (modules
and native exports), BA_* (configuration). OpenSound is the product application.
No Manager/Owner/Chef role supplies authority. Ban and Kick are distinct;
[ban retention](SESSION_MEMBERSHIP.md#implementation-gap) still needs correction.
