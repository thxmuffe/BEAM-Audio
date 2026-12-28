# Device

The [local Erlang API](device.erl) starts a Device with its own command
providers. These Devices use the existing Swarm host and have no audio workers.
An application using the default Device can inspect and invoke its installed
providers with the handle `default`. The application owns that Device's lifetime.

## A simulated refrigerator

Put this module on the Erlang code path alongside the compiled core.

```erlang
-module(refrigeration).
-behaviour(swarm_device_api).
-export([commands/0,command/2]).

commands() ->
    [{temperature,owner,read,<<"Temperature in Celsius.">>,[]}].

command(temperature,_) -> {ok,4.2}.
```

From an Erlang shell with the core and its dependencies available, start the
host once per VM. An embedding application should supervise it.

```erlang
{ok, Host} = swarm_devices:start_link(),
{ok, Fridge} = device:start(#{name => <<"Kitchen">>,
                              components => [refrigeration]}),
#{refrigeration := Commands} = device:describe(Fridge),
#{<<"result">> := 4.2} = device:invoke(Fridge,refrigeration,temperature,#{}),
ok = device:stop(Fridge),
ok = gen_server:stop(Host).
```

- `start/1` accepts a binary name, optional persistence directory `root` and
  optional list of trusted provider modules. Each Device retains its own
  built-in commands. The host must already be running.
- `describe/1` returns the local provider modules and their existing
  [command descriptors](../Swarm/api/swarm_device_api.erl). Keep declarations
  stable and side-effect free. The current CLI requires unique method names
  across providers. A collision fails startup with `{error,invalid_components}`.
- `invoke/4` takes the handle, provider module, command atom and request map
  with binary keys. It selects the method and returns the usual Device API
  reply, or `{error,unsupported}` for an unknown provider or command.
  This is a trusted local owner call. Remote clients must go through existing
  access checks. Never construct module or command atoms from network input.
- `stop/1` stops a Device created by `start/1`. Its handle becomes invalid.

See the [executable example](../../tests/Device/unit/device_tests.erl) and
[architecture and proposed extensions](../../docs/DEVICE.md).
