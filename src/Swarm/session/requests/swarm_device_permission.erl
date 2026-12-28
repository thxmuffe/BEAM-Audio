%% What this Device may do now: its owner's consent (swarm_device_config) and,
%% to broadcast, its Session's on-air privilege. Execution checks, not a
%% boundary against compromised local BEAM code.
-module(swarm_device_permission).
-export([allowed/1,enter/1,valid/2]).
allowed(broadcast) ->
    try swarm_join:broadcast() andalso lists:member(<<"on_air">>,maps:get(privileges,swarm_session:status(),[]))
    catch exit:_ -> false end;
allowed(playback) -> swarm_device_config:allowed(speaker);
allowed(record) -> swarm_device_config:allowed(microphone);
allowed(microphone) -> allowed(record);
allowed(calibrate_microphone) -> swarm_device_config:allowed(calibrate_microphone);
allowed(calibrate_speaker) -> swarm_device_config:allowed(calibrate_speaker);
allowed(dsp) -> swarm_device_config:allowed(dsp);
allowed(inspect) -> swarm_device_config:allowed(inspect);
allowed(_) -> false.

key(playback) -> speaker;
key(record) -> microphone;
key(microphone) -> microphone;
key(K) -> K.
enter(broadcast) ->
    case allowed(broadcast) of true -> swarm_join:broadcast_token();false -> {error,consent_required} end;
enter(Operation) ->
    try
        Key=key(Operation),
        ok=swarm_device_scope:join(swarm_permission_pg,Key),
        swarm_device_config:token(Key)
    catch exit:_ -> {error,permission_registry_unavailable} end.
valid(broadcast,Token) -> try allowed(broadcast) andalso swarm_join:broadcast_token()=:={ok,Token} catch exit:_ -> false end;
valid(Operation,Token) -> swarm_device_config:token(key(Operation))=:={ok,Token}.
