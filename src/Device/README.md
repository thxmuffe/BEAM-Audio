# Device

The [local Erlang API](device.erl) starts a Device with its own command
providers. These Devices use the existing Swarm host and have no audio workers.
An application using the default Device can inspect and invoke its installed
providers with the handle `default`. The application owns that Device's lifetime.

## Audio

The default BEAM Audio application selects [ba_audio_api](../Apps/bridge/ba_audio_api.erl)
at startup. Its `children/0` starts the audio worker after Reception.
Use the [application configuration](../ba_device.app.src) for the full set of
Session workers, policies and gossip owners. The shared CLI selects
`ba_audio_api:silent_components/0` to follow Session settings without playback.

## A simulated refrigerator

Put this module on the Erlang code path alongside the compiled core.

```erlang
-module(refrigeration).
-behaviour(device_api).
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
  [command descriptors](device_api.erl). Keep declarations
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

## Enum parameters

Declare the choices in the parameter type. The policy command uses

```erlang
{<<"value">>, {enum,[always,ask,no]}, required, <<"How to answer.">>}
```

Send `<<"ask">>` in a request. The provider receives the atom `ask`.
Binary choices stay binary, as with privilege names. Only declared values
are accepted. Optional parameters can be omitted. An empty enum or two
choices with the same wire name fail provider validation.

Read `{enum,Values}` from `device:describe/1` and use
`device_api:enum_names(Values)` for the strings a client can send.
The assistant generates its help from those same names. Rights and
resource keys depend on the selected Device. An advertised right can be
requested even when the Device does not hold it.

## When a component starts

Both the default Device and hosted Devices use the same command checks and
OTP worker order. Select startup providers through the application's
`device_apis` for the default Device or the `components` option for a hosted
Device. A provider can return standard OTP child specifications:

```erlang
children() ->
    [#{id => refrigerator_controller,
       start => {refrigerator_controller,start_link,[]}}].
```

Export `children/0` alongside `commands/0` and `command/2`. Return child
specifications without starting processes. Workers start after Reception
and before Sessions, and stop with their Device. Avoid VM-wide names for
per-Device resources. See the [sensor fixture](../../tests/Device/unit/device_sensor.erl).

To add commands after startup, call `device:install(Handle, Module)` from
trusted application code. Use `default` for the application's own Device.
Registration is idempotent and visible to existing Sessions. It does not
write settings to disk or alter the other Devices in the VM. A new provider
exporting `children/0` returns `{error,requires_restart}` and remains absent.
Include it at the next startup, or supervise its workers in your own OTP
application and install a command-only provider. Duplicate method names
return `{error,invalid_components}`.

## Migrating command providers

Use `-behaviour(device_api).` and `device_api:command()` for provider types.
Use `device_api:commands/0` for the combined catalogue and
`device_api:methods/1` for the caller's permitted methods. Providers keep
their existing `commands/0` and `command/2` callbacks. The built-in
`swarm_device_api` provider still handles network operations. A bare
`swarm_device:start/1` handle cannot install application providers.

## Rights and consent

Use `device_rights` for membership actions and `device_consent` for local
approval settings. The CLI and JSON method names are unchanged. Erlang
callers of `device:invoke/4` should use the provider shown by
`device:describe/1`. Bare Swarm handles no longer expose the Device rights,
automation and history commands. Use `device:start/1` for those operations.

```erlang
device:invoke(Device, device_rights, request_privilege,
              #{<<"session">> => Tab, <<"privilege">> => <<"grant">>}).
device:invoke(Device, device_consent, policy,
              #{<<"key">> => <<"inspect">>, <<"value">> => <<"ask">>}).
```

The first request applies to one membership. The second changes local
inspection policy across the Device. See [resource policies](../../docs/DEVICE.md#membership-rights-and-local-consent).
