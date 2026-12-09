# Names and identity

- Application: `ba_device`; entry point and CLI command: `beamaudio`.
- Core modules, processes and native exports: `ba_`; configuration: `BA_*`.
- Product applications: OpenSound; shared Swift UI package: OpenSoundKit.
- Session trees: ba_session_sup; tabs: ba_sessions; namespace: ba_session_scope.
- Invitations: current `beamaudio://s/<ticket>` format only.
- Use [current design and terminology](DESIGN.md), including the distinction between Ban and Kick.

Keep identity seeds, platform Keychain/DPAPI identifiers, established invitation
schemes and transport authentication constants stable. A source rename must not
create a new Device identity or silently change the Reception contract.
Never persist runtime PIDs, sockets or monotonic deadlines as ownership evidence.
The earlier namespace migration is historical, not an instruction to rebuild
or redeploy Reception for ordinary feature changes.

Folders: [CODE_LAYOUT](CODE_LAYOUT.md). Current commands: [CLI](../src/cli/README.md).
