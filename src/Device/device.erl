%% Local owner API. Components are existing command providers, scoped to
%% the Device. Never send provider module names to peers.
-module(device).
-export([start/1,install/2,stop/1,describe/1,invoke/4]).

-spec start(#{name := binary(),root => file:filename(),components => [module()]}) ->
    {ok,swarm_device:handle()} | {error,term()}.
start(Options) ->
    #{device_apis := Defaults}=swarm_devices:components(),
    Providers=Defaults++maps:get(components,Options,[]),
    swarm_device:start(Options,#{command_api => device_api,device_apis => Providers,resource_policy => device_consent}).

%% Late extensions add commands. Workers belong to the startup tree or
%% the extension's own OTP supervisor. Serialize registration in this VM only.
-spec install(swarm_device:device(),module()) -> ok | {error,atom()}.
install(Device,Module) when is_atom(Module) ->
    swarm_device:run(Device,fun() ->
        case swarm_settings:component(command_api) of
            device_api -> global:trans({{?MODULE,Device},self()},fun() -> install(Module) end,[node()]);
            _ -> {error,unsupported}
        end
    end).

install(Module) ->
    Providers=swarm_settings:component(device_apis),
    case lists:member(Module,Providers) of
        true -> ok;
        false ->
            New=Providers++[Module],
            case device_api:validate(New) of
                ok ->
                    case erlang:function_exported(Module,children,0) of
                        true -> {error,requires_restart};
                        false -> swarm_settings:set_device_apis(New)
                    end;
                Error -> Error
            end
    end.

stop(Device) -> swarm_device:stop(Device).

describe(Device) ->
    swarm_device:run(Device,fun() -> maps:from_list(device_api:tables()) end).

invoke(Device,Component,Action,Args) when is_atom(Action),is_map(Args) ->
    case lists:keymember(Action,1,maps:get(Component,describe(Device),[])) of
        true -> swarm_device:request(Device,Args#{<<"method">> => atom_to_binary(Action)});
        false -> {error,unsupported}
    end.
