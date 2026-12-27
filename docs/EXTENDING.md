# Building on BEAM Audio

You can write your own application without changing this repository. Start with the
first way below that is enough.

| You want to | Use | Written in |
|---|---|---|
| Script or automate Devices | The [CLI](../Swarm_src/cli/README.md) with JSON output | Anything |
| Control a running Device from your program | The [Device API](../Swarm_src/cli/README.md#generic-device-api-calls) | Anything |
| Make your own interface | Your own [web assets](../Swarm_src/webapp/README.md#start-it): `beamaudio ui --assets DIR` | HTML and JavaScript |
| Run your own code inside a Device | An OTP application, below | Erlang or Elixir |
| Work out calibration your own way | A [calibration provider](protocols/calibration.md#calibration-provider) | Erlang or Elixir |
| Take part in a Session with your own software | The [protocols](PROTOCOLS.md) | Anything |

```bash
beamaudio call device --devicename NAME --request '{"method":"snapshot"}'
```

## Your code inside a Device

Write an ordinary OTP application with its own supervisor, put it on the code path
and name it in `BA_EXTENSIONS`. The Device starts it after itself, and runs
without it if it cannot start.

This calibration provider answers every round with "no change":

```erlang
%% my_audio/src/my_calibration.erl
-module(my_calibration).
-behaviour(gen_server).
-export([start_link/0,init/1,handle_call/3,handle_cast/2]).

start_link() -> gen_server:start_link({local,ba_calibration_provider},?MODULE,[],[]).
init([]) -> {ok,none}.
handle_call({calibration,1,#{device := Device}},_From,State) ->
    {reply,{ok,#{Device => 0}},State};
handle_call(_,_From,State) -> {reply,{error,unsupported},State}.
handle_cast(_,State) -> {noreply,State}.
```

Start it from your application's supervisor, compile with `rebar3 compile`, then:

```bash
ERL_LIBS=/path/to/my_audio/_build/default/lib BA_EXTENSIONS=my_audio beamaudio new device --devicename mine
```

If the application does not start, the reason is in the Device's `runtime.log`.

## Good to know

- Your code runs with all the Device's rights. Run only code you trust.
- Audio stays in native code. Send settings and results through Erlang, never sound.
- Only the provider contract has a version. Other modules can change, so call the
  Device API rather than internal modules.
- Keep each Device's consent: ask through the API, and accept a refusal.
- BEAM Audio is licensed under [Apache 2.0](../LICENSE), so your application can
  have its own licence.
