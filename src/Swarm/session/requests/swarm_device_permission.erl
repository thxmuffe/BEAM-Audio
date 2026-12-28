%% Register with the revocation barrier before reading the current token.
%% Standalone Swarm uses this for inspection.
-module(swarm_device_permission).
-export([enter/1,valid/2]).
enter(Key) ->
    try
        ok=swarm_device_scope:join(swarm_permission_pg,Key),
        swarm_device_config:token(Key)
    catch exit:_ -> {error,permission_registry_unavailable} end.
valid(Key,Token) -> swarm_device_config:token(Key)=:={ok,Token}.
