%% The audio application's resources and the operations that use them.
-module(ba_audio_policy).
-export([resources/0,allowed/1,enter/1,valid/2,calibration_role/0,volume_request/1]).

resources() ->
    Base=device_consent:resources(),
    Rights=maps:get(rights,Base),
    Base#{protected := [speaker,microphone,calibrate_microphone,calibrate_speaker,dsp|maps:get(protected,Base)],
          uses := [playback_control|maps:get(uses,Base)],
          rights := Rights#{<<"on_air">> => on_air_requests},
          revoked := #{<<"on_air">> => fun() -> swarm_join:revoke(broadcast) end},
          live := [speaker,microphone],required := [broadcast,microphone,speaker],
          extra := [broadcast],preserve := [playback_control],
          groups := #{calibration => [calibrate_microphone,calibrate_speaker]},
          reset := #{microphone => mic_live},
          after_policy => #{{speaker,always} => fun() -> swarm_settings:put(muted,false) end},
          actions := (maps:get(actions,Base))#{playback_control => fun ba_playback_control:answer/2}}.

allowed(broadcast) ->
    case enter(broadcast) of {ok,_} -> true;_ -> false end;
allowed(Operation) -> device_consent:allowed(key(Operation)).

key(playback) -> speaker;
key(record) -> microphone;
key(Key) -> Key.

enter(broadcast) ->
    try
        case device_rights:holds(on_air) of
            true -> swarm_join:consent_token(broadcast);
            false -> {error,consent_required}
        end
    catch exit:_ -> {error,consent_required} end;
enter(Operation) -> device_consent:enter(key(Operation)).

valid(broadcast,Token) ->
    enter(broadcast)=:={ok,Token};
valid(Operation,Token) -> device_consent:valid(key(Operation),Token).

%% A muted microphone is different from refusing it for the round.
calibration_role() ->
    case swarm_device_config:published() of
        #{policies := #{calibrate_speaker := no}} -> skip;
        #{policies := #{calibrate_microphone := no}} -> skip;
        #{policies := #{microphone := no}} -> speaker;
        #{policies := _} -> measure;
        _ -> skip
    end.

volume_request(none) -> swarm_device_config:notice(none);
volume_request(Request) -> swarm_device_config:notice(Request#{key => calibration_volume}).
