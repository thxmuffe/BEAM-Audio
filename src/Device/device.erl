%% Local owner API. Components are existing command providers, scoped to
%% the Device. Never send provider module names to peers.
-module(device).
-export([start/1,stop/1,describe/1,invoke/4]).

-spec start(#{name := binary(),root => file:filename(),components => [module()]}) ->
    {ok,swarm_device:handle()} | {error,term()}.
start(Options) ->
    #{device_apis := Defaults}=swarm_devices:components(),
    Providers=Defaults++maps:get(components,Options,[]),
    case valid(Providers) of
        true -> swarm_device:start(Options,#{device_apis => Providers});
        false -> {error,invalid_components}
    end.

%% The existing CLI has a flat method namespace. Reject collisions before
%% starting any workers, including clashes with the built-in commands.
valid(Providers) ->
    try
        Tables=swarm_device_api:tables(Providers),
        Commands=lists:append([Rows || {_,Rows} <- Tables]),
        Names=[N || {N,_,_,_,_} <- Commands,is_atom(N)],
        length(lists:usort(Names))=:=length(Commands)
    catch error:undef -> false; error:badarg -> false end.

stop(Device) -> swarm_device:stop(Device).

describe(Device) ->
    swarm_device:run(Device,fun() -> maps:from_list(swarm_device_api:tables()) end).

invoke(Device,Component,Action,Args) when is_atom(Action),is_map(Args) ->
    case lists:keymember(Action,1,maps:get(Component,describe(Device),[])) of
        true -> swarm_device:request(Device,Args#{<<"method">> => atom_to_binary(Action)});
        false -> {error,unsupported}
    end.
