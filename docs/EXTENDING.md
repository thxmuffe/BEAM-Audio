# Building on BEAM Audio

You can write your own application without changing this repository. Start with the
first way below that is enough.

| You want to | Use | Written in |
|---|---|---|
| Script or automate Devices | The [CLI](../src/Apps/cli/README.md) with JSON output | Anything |
| Control a running Device from your program | The [Device API](../src/Apps/cli/README.md#generic-device-api-calls) | Anything |
| Make your own interface | Your own [web assets](../src/Apps/webapp/README.md#start-it): `beamaudio ui --assets DIR` | HTML and JavaScript |
| Start independent Devices with local command providers | [Device](../src/Device/README.md) | Erlang |
| Run your own code inside a Device | An OTP application, below | Erlang or Elixir |
| Calibrate a Session your own way | A [calibration controller](protocols/calibration.md#session-controller) | Erlang or Elixir |
| Add your own Chat commands | A `chat_commands` module, below | Erlang or Elixir |
| Take part in a Session with your own software | The [protocols](PROTOCOLS.md) | Anything |

```bash
beamaudio call device --devicename NAME --request '{"method":"snapshot"}'
```

## Your code inside a Device

Write an ordinary OTP application with its own supervisor, put it on the code path
and name it in `BA_EXTENSIONS`. The Device starts it after itself, and runs
without it if it cannot start.

This application adds the command `hello` to the Device API:

```erlang
%% my_audio/src/my_audio_app.erl
-module(my_audio_app).
-behaviour(application).
-behaviour(swarm_device_api).
-export([start/2,stop/1,commands/0,command/2]).

start(_,_) ->
    {ok,Apis}=application:get_env(ba_device,device_apis),
    ok=application:set_env(ba_device,device_apis,Apis++[?MODULE]),
    my_audio_sup:start_link().
stop(_) -> ok.

commands() -> [{hello,owner,read,<<"Says hello.">>,[]}].
command(hello,_) -> {ok,<<"Hello">>}.
```

Compile with `rebar3 compile`, then:

```bash
ERL_LIBS=/path/to/my_audio/_build/default/lib BA_EXTENSIONS=my_audio beamaudio new device --devicename mine
```

If the application does not start, the reason is in the Device's `runtime.log`.

For a Chat command, name a module in `start/2` and hand on what is not yours:

```erlang
ok=application:set_env(ba_device,chat_commands,my_audio_chat),

%% my_audio_chat.erl: ok, {error,Text}, or unhandled for an ordinary message
command(<<"/hello">>) -> ok;
command(Text) -> ba_chat_command:command(Text).
```

## Good to know

- Your code runs with all the Device's rights. Run only code you trust.
- Audio stays in native code. Send settings and results through Erlang, never sound.
- Internal modules can change, so prefer the Device API to them.
- Keep each Device's consent: ask through the API, and accept a refusal.
- BEAM Audio is licensed under [Apache 2.0](../LICENSE), so your application can
  have its own licence.
