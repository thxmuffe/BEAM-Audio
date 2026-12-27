# AVOIN MCP adapter

A desktop MCP client starts [avoin-mcp](../../../aliases/avoin-mcp) over
stdio. The process uses the official [Python SDK](https://py.sdk.modelcontextprotocol.io/)
and calls the public `beamaudio call device` CLI for a single local Device.
The Device owns all Session routing, inspection decisions and remote replies.
The MCP adapter has no listening port, AI login or provider key.

## Try it on macOS

Use a built BEAM Audio CLI, Python 3.11 or newer, and a running CLI-managed
Device such as the one started by `beamaudio ui`. From the BEAM-Audio
checkout, set up the adapter once.

```sh
python3 -m venv builds/mcp
builds/mcp/bin/python -m pip install -r Swarm_src/assistant/mcp/requirements.txt
```

Add the following stdio server to the desktop client's MCP configuration.
Replace the command with the absolute path in your checkout. The client
starts the process itself. The Device name is fixed at startup and defaults
to `AVOIN`. The client needs access to the same user's CLI profile.

```json
{
  "mcpServers": {
    "avoin": {
      "command": "/absolute/path/to/BEAM-Audio/aliases/avoin-mcp",
      "args": ["--devicename", "AVOIN"]
    }
  }
}
```

Try asking “Which Devices are in my Session? Check whether my Mac and phone
have a running speaker and explain their clock status.”

The [message guide](messages.md) is available through `describe_messages`
and the MCP resource `avoin://docs/messages`. No client-specific skill
is required. Talk to the assistant in the MCP client. The native AVOIN
app handles `/ai` separately. The Device refuses to gossip those commands.
Never put credentials in Session Chat.

The client gets the BEAM Audio version as the server's version;
`avoin-mcp --version` prints it.

## Authority and data

- Discovery returns open Session names and IDs, responding Device names and
  IDs, and which Device is local. This metadata is visible to the client
  without an Inspect grant. A cloud assistant may send tool results to its provider.
- The adapter only constructs `list_sessions`, `session_devices` and typed
  `inspect` calls, `session_report` and `assistant_spec`, whose advice on finding a
  cause `/ai` gets too. The report
  has Device names and numbers, but no output names, Chat or logs.
- `send_message` posts to Chat as the local Device, so it can also run Chat commands
  that change other Devices, `/calibrate` among them. Experimental: the target's
  settings and the local Device's privileges are the only limits. Ordinary text is
  marked `AI:`. Most MCP clients ask you before such a tool runs. It selects a small set of fields from the CLI replies.
  Raw snapshots, Chat, logs, invitations, audio and credential fields are
  excluded from tool output.
- The target's existing Inspect policy decides each read. A local request
  appears as `local`. A peer sees the surrogate's Device identity. Existing
  approvals and Auto Accept apply, including approvals given to that identity
  before the MCP client connected. Only enable the adapter for a trusted client.
- Each server process keeps up to eight uncollected replies in memory. A
  request ID is single-use and expires after 30 seconds. A pending approval
  requires a fresh request after the user responds. Disconnecting ends the
  adapter and leaves the Device and its approval settings running.

## Implementation plan

1. **Implemented** — local discovery, the message catalogue, approved state
   and capabilities reads, single-use replies, and a report over time, and Chat messages and commands. The adapter can attach to
   the CLI-managed web Device. Direct native app attachment is still open.
2. **Next** — give the assistant a distinct requester identity in the Device
   approval UI and preserve attribution when relaying a request. Keep the
   surrogate responsible for signing requests. Verify independent revocation.
3. **Then** — introduce further control messages only where both local
   and remote targets follow the same approval path. Start with one action
   and verify refusal, expiration, approval and completion before adding more.
   Keep the owner API, arbitrary commands and permission changes inaccessible.

## Verification

With the CLI and local Reception fixture built, run
`builds/mcp/bin/python -B Swarm_src/assistant/mcp/test_integration.py`. It uses a temporary
profile, two CLI Devices, a loopback Reception and a real MCP stdio client.
It checks discovery, documentation, invalid requests, one-shot replies, the report, a Chat message and
both targets' Inspect policies. It does not configure a desktop AI client.
