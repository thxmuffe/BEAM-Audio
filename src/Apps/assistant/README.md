# Ask an AI about a Device

A developer's tool on the command line. BEAM Audio's own web page has no
assistant. A product can offer one from the same code: AVOIN has `/ai` in its Chat.

```sh
beamaudio /ai login
beamaudio /ai "login chatgpt"
beamaudio /ai status
beamaudio /ai "Why did the iPhone speaker stop when the Mac left?"
beamaudio /ai "Check the last calibration" --devicename CLI
beamaudio /ai models
beamaudio /ai model MODEL_ID
beamaudio /ai logout
```

Login opens your browser and needs no running Device. A question needs a
running local Device that has joined the Session. With no explicit Device the
CLI uses the same local selection as `beamaudio list`. Use `--devicename` to
remove ambiguity.

Each question is private and independent. ChatGPT receives your question
and can request up to eight tool rounds. Owner questions can read and
change Device state, including configuration, calibration and native audio
test controls. Actions take effect on the selected Device. Results may
include Device names, IDs, network information, timing and audio state.
The `manual` command searches the installed source index. For example, ask
`beamaudio /ai "How does swarm_reception_sup:relay_needed/1 affect joining?"`.
Search results include code references and comments. Inspect permissions
apply. Runtime log summaries contain recognized error tags, relay failures,
BEAM Audio module names and source locations from a bounded chunk. Raw logs, Session chat and invitation
links are excluded. Past events may not be recoverable. Questions typed
as arguments may appear in your shell history. Never pass credentials.

The login is stored for the current OS user, separate from native apps. On
macOS the build compiles a Keychain helper in `builds/Apps/CLI/ba_keychain`.
Linux requires Python 3 with keyring and a working Secret Service. Windows
requires Python with keyring and Windows Credential Manager. There is no
plaintext fallback.

## In a product

- `ba_assistant:run/2` answers one request: ChatGPT, OpenRouter or Ollama. The host
  gives it the saved login and opens the browser. `request/1` is the same for a
  native app, as its `assistant` host handler.
- `ba_assistant_tools` tells a model what it may do on this Device, and checks
  each call: changes only in a turn the owner started.
- `ba_cli_ai:request/1` can serve the web page's private route (`ai_handler`).
- `assistant_name` is what sign-in pages and the model call the product.
