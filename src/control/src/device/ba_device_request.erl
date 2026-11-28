%% The one request/approval pipeline. The Device that would act on a request
%% decides it here, for every requester alike:
%%
%%   1. authenticate: the request carries its sender's signature and names this
%%      Device and the current Session policy (ba_session_control_protocol).
%%   2. authorize/4:  the sender's Session rights allow the operation, and the
%%      request is recent enough for its kind.
%%   3. execute/3:    the one module that executes this kind of Session request
%%      receives it (executor/1).
%%   4. approve/2,3:  the executor asks this Device's user. Always approves
%%      automatically, Ask leaves the request for the user, No refuses.
%%      Requests that only exercise a Session right the requester holds
%%      approve automatically. The executor acts only on an approved request.
%%
%% Each stage is evaluated per request against current state. A resource grant
%% permits future requests. An action approval consumes one pending request.
%% Every per-kind rule (rights, age, executor) is in this module.
-module(ba_device_request).
-export([authorize/4,execute/3,approve/2,approve/3]).

%% Rights are the requester's Session permissions from installed policy; Age is
%% how long ago the requester sent it, in milliseconds.
authorize(Op,Payload,Permissions,Age) ->
    Rights = case required(Op,Payload) of
        [] -> true;
        Any -> lists:any(fun(P) -> lists:member(P,Permissions) end,Any)
    end,
    case Rights andalso Age =< max_age(Op,Payload) of
        true -> ok;
        false -> {error,forbidden}
    end.

%% Every authorized Session request goes to the module that executes its kind.
execute(Peer,#{<<"kind">> := Kind}=Payload,Context) -> (executor(Kind)):execute(Peer,Payload,Context).
executor(Kind) when Kind=:= <<"playback_step">>;Kind=:= <<"playback_result">> -> ba_playback_control;
executor(Kind) when Kind=:= <<"digest">>;Kind=:= <<"summary">>;Kind=:= <<"records">> -> ba_session_gossip;
executor(<<"path">>) -> ba_direct;
executor(_) -> ba_session_membership.

%% One-shot actions must be fresh: a delayed "next track" would surprise.
max_age(<<"session.request">>,#{<<"kind">> := <<"playback_step">>}) -> 30000;
max_age(_,_) -> infinity.

%% Any one listed right suffices; [] means every Session member may ask.
required(<<"status.read">>,_) -> [status_read];
required(<<"capabilities.read">>,_) -> [capabilities_read];
required(<<"inspect.read">>,_) -> [capabilities_read];
required(<<"stream.message">>,#{<<"kind">> := <<"subscribe">>}) -> [stream_subscribe];
required(<<"session.request">>,#{<<"kind">> := <<"playback_step">>}) -> [stream_subscribe];
%% Session requests, answered by the Device able to execute them (a grant holder,
%% or the target of End). Anyone may ask for or give up a privilege.
%% Microphone publishers need no on_air privilege, so all members may ask a
%% grant holder to adjust timing. Only grant holders sign the shared setting.
required(<<"session.request">>,#{<<"kind">> := <<"response_request">>,<<"selection">> := _}) -> [stream_publish];
required(<<"session.request">>,#{<<"kind">> := <<"rename_request">>}) -> [stream_publish];
required(<<"session.request">>,#{<<"kind">> := Kind}) when Kind=:= <<"remove_request">>;Kind=:= <<"ended">> -> [end_session];
required(_,_) -> [].

%% Every approval uses the same serialized Device settings owner.
approve(Use,Requester) ->
    try ba_device_config:request(Use,Requester)
    catch exit:_ -> {error,consent_required} end.

approve(Use,Requester,Action) ->
    try ba_device_config:request_action(Use,Requester,Action)
    catch exit:_ -> {error,consent_required} end.
