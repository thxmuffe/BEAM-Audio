# BEAM Audio

The open core of the system: an Erlang/OTP runtime with native audio
components, controlled through the public `beamaudio` CLI. It must build and
work without any product built on it. It has building blocks; features that an
application makes from them, and their commands, belong in that application
([extending](docs/EXTENDING.md)).

- **Build:** `./build.sh` ([building](docs/BUILDING.md)). Everything generated
  goes under `builds/`; change sources, never generated files.
- **Test:** run the unit tests that cover your change, `rebar3 eunit`.
  `testall list` shows the rest.
- **Design:** Erlang connects, authorizes and supervises. Audio stays in native
  code and never passes through Erlang ([design](docs/DESIGN.md)).
- **Style:** prefer OTP and existing code to new code. Keep changes small and
  readable, and avoid unrelated edits.
- **System tests** start, control and inspect Devices only through the
  `beamaudio` CLI ([usage](src/Apps/cli/README.md)). Extend its Device API when
  something is missing.
- **Why did a Session misbehave?** Start with `beamaudio report --summary`, then
  follow [the investigation guide](docs/INVESTIGATING.md): what data exists, how to
  read it, and what earlier cases taught. Find the root cause, and know when to stop.
- **Never** put invitation links, credentials or identity seeds in code, logs
  or commits.
- Update the documentation with the change. Say what you tested and what you
  did not.
