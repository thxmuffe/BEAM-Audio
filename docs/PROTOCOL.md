# BEAM Audio protocol details

Companion to [DESIGN.md](DESIGN.md). Draft for review; derived from the source of
2026-12-09. It holds the byte-level formats, key derivations and rights rules that the design
document only summarises. Where the two differ, check the source.

## 1. Neighbour link messages

A message between neighbours is built in layers.

1. **Transport.** One datagram over the ICE direct path, at most 1,200 bytes. A message that
   would not fit is sent through Reception instead.
2. **Seal.** The datagram is a COSE_Encrypt0 object (ChaCha20/Poly1305) under the Session's
   envelope key. Its external AAD is `beamaudio-gossip/v1:` plus the Session ID, which binds it
   to the Session. Everything below is hidden from Reception and from anyone without the link.
3. **Frame.** The sealed content is a CBOR map with a `kind` and a `record`:

| `kind` | Extra fields | Use |
| --- | --- | --- |
| `river` | | A gossip record to forward (the wire name; "river" is an old term awaiting rename) |
| `neighbour` | | Neighbour request or answer, between two directly linked Devices |
| `introduce` | `hops` | A neighbour search spread to others: at most 3 hops, 2 neighbours each time, within 250 ms of the record's time; a Device remembers up to 64 |
| `control` | | An addressed record: reads, answers, stream setup |
| `relay` | `to` (Device key), `message` (an inner `control` frame) | A neighbour carries an addressed record onward to a Device it is not linked to |

4. **Record.** The `record` is a byte string holding one signed record (DESIGN section 7.2): a COSE_Sign1
   object (EdDSA, protected header algorithm -8). Its external AAD is `beamaudio-gossip-record/v4:`
   plus the Session ID. Its payload is a CBOR map with `author` (the 32-byte Ed25519 key), `join`
   (the 64-byte join certificate), `topic` (text, at most 160 bytes), `value`, `revision` and,
   for topics addressed to a Device, `subject` (32 bytes). IDs travel as raw bytes and are shown
   as hex in code and logs. A signed record is at most 1,090 bytes, so the sealed frame stays
   within one datagram.

Through Reception the same sealed bytes travel base64-encoded in a `session_gossip` envelope of at
most 32,768 bytes. Reception cannot read them.

## 2. Keys and the join certificate

Everything comes from the link's 128-bit secret and the Device's own key.

| Item | How it is made | Used for |
| --- | --- | --- |
| Device key | Ed25519, from a 32-byte seed the launcher supplies (`BA_IDENTITY_SEED`); the seed stays in the platform keychain | Signing records; Reception authentication |
| Session ID | First 16 bytes of SHA-256 over the creator's key and the nonce | Naming the Session; binding signatures and seals to it |
| Invitation key | Ed25519 key pair from SHA-256(`beamaudio-session-invitation-key/v1:` + secret) | Anyone with the link can derive it |
| Join certificate | The invitation key's signature over `beamaudio-session-join/v1:` + Session ID + Device ID (64 bytes) | Proving the author holds the link; carried in every record |
| Envelope key | SHA-256(`beamaudio-session-envelope/v1:` + secret), 32 bytes | Sealing Session messages; Reception does not have it |
| Mailbox ID | First 16 bytes of SHA-256(`beamaudio-session-mailbox/v1:` + secret) | The name Devices meet under at Reception |

A Device checks every record's signature against its author's key and its join certificate
against the Session's public invitation key. This proves the author holds the link. It does
not prove any right.

## 3. Rights and Session settings

- **Rights.** There are three: `grant` (give and take rights, change Session settings), `on_air`
  (publish system audio; a microphone needs only the Device's own consent) and `ban`. The
  creator holds all three, and creating a Session is the one grant nobody gives. `kick_everyone`
  was replaced by `ban` on 2026-12-02.
- **How a right is held.** Every Device promises the rights it holds in its `privileges` record.
  Nobody checks the promise.
- **How a right is given.** A Device that wants a right promises a `wish:<right>`. A grant holder
  answers with `privilege:<right>` (held, or declined, or taken back), according to its own
  setting: Always, Ask or No. A wish stays open until answered. The Device follows the newest
  answer about itself.
- **Session settings.** Two exist: `session_name` (1 to 128 bytes of text) and `response_setting`
  (the Response time, section 5). A grant holder writes a setting as a Session record. The newest
  revision from any author stands. A Device without `grant` makes a wish and the grant holders
  decide. Automatic Response time changes are written by the grant holder with the lowest
  Device ID.
- **Ban.** A holder of `ban` writes a `ban` record about a Device. The newest record from any
  author stands, every Device refuses a banned Device's records, and the banned Device leaves
  and forgets the link. How Kick and Ban should work is to be designed.
