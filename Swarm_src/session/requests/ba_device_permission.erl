%% What this Device may do now: its owner's consent (ba_device_config) and,
%% to broadcast, its Session's on-air privilege. Execution checks, not a
%% boundary against compromised local BEAM code.
-module(ba_device_permission).
-export([allowed/1,enter/1,valid/2]).
allowed(broadcast) ->
    try swarm_join:broadcast() andalso lists:member(<<"on_air">>,maps:get(privileges,ba_session:status(),[]))
    catch exit:_ -> false end;
allowed(playback) -> ba_device_config:allowed(speaker);
allowed(record) -> ba_device_config:allowed(microphone);
allowed(microphone) -> allowed(record);
allowed(calibrate_microphone) -> ba_device_config:allowed(calibrate_microphone);
allowed(calibrate_speaker) -> ba_device_config:allowed(calibrate_speaker);
allowed(dsp) -> ba_device_config:allowed(dsp);
allowed(inspect) -> ba_device_config:allowed(inspect);
allowed(_) -> false.

key(playback) -> speaker;
key(record) -> microphone;
key(microphone) -> microphone;
key(K) -> K.
enter(broadcast) ->
    case allowed(broadcast) of true -> swarm_join:broadcast_token();false -> {error,consent_required} end;
enter(Operation) ->
    try
        Registry=whereis(ba_permission_pg),Group=key(Operation),
        case get({permission_registry,Group})=:=Registry andalso Registry=/=undefined of
            true -> ok;false -> pg:join(ba_permission_pg,Group,self()),put({permission_registry,Group},Registry)
        end,
        ba_device_config:token(Group)
    catch exit:_ -> {error,permission_registry_unavailable} end.
valid(broadcast,Token) -> try allowed(broadcast) andalso swarm_join:broadcast_token()=:={ok,Token} catch exit:_ -> false end;
valid(Operation,Token) -> ba_device_config:token(key(Operation))=:={ok,Token}.
