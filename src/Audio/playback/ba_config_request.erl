%% BEAM Audio settings, sender privileges and the actions taken after approval.
-module(ba_config_request).
-behaviour(swarm_config_request).
-export([approvals/0,authorize/2,valid/2,valid_status/1,text/2,said/2,apply_change/4]).
-ifdef(TEST).
-export([external/2]).
-endif.
-define(STATUSES,[<<"done">>,<<"waiting_for_approval">>,<<"declined">>,<<"refused">>,<<"no_volume_control">>,
                   <<"no_external_speaker">>,<<"failed">>]).

%% What `/config auto-approve` may name, and the choice it sets to Always.
approvals() ->
    [{<<"calibration">>,calibration},{<<"speaker">>,speaker},{<<"inspection">>,inspect},
     {<<"location">>,location},{<<"processing">>,dsp}].

%% Grant holders can ask for any change. An on-air Device can also ask
%% where to play. Only the local microphone button can open the microphone.
authorize(Kind,#{id := Self,grant_holders := Hosts,privileges := Mine}) ->
    case lists:member(Self,Hosts) orelse (Kind=:= <<"speaker">> andalso swarm_privileges:has(on_air,Mine)) of
        true -> ok;
        false -> {error,<<"Only a Device that can give rights can ask everyone to change settings.">>}
    end;
authorize(_,_) -> {error,<<"Join a Session before using Chat.">>}.

valid_status(Status) -> lists:member(Status,?STATUSES).

valid(<<"volume">>,V) -> is_integer(V) andalso V>=1 andalso V=<100;
valid(<<"speaker">>,V) -> V=:= <<"external">> orelse V=:= <<"system">>;
valid(<<"preset">>,V) -> V=:= <<"friendly">>;
valid(<<"approve">>,V) ->
    is_list(V) andalso V=/=[] andalso length(V)=<length(approvals()) andalso
        lists:all(fun(N) -> lists:keymember(N,1,approvals()) end,V);
valid(_,_) -> false.

%% Volume may complete later, when the app returns to the foreground.
apply_change(From,<<"volume">>,V,Id) ->
    ba_session_device_handler:follow_volume(#{round => Id,from => From,volume => V}),
    pending;
apply_change(_,<<"speaker">>,To,_) -> use_speaker(To);
apply_change(_,Kind,Value,_) ->
    Results=case Kind of
        <<"preset">> -> [swarm_device_config:preset(friendly,#{})];
        <<"approve">> -> [swarm_device_config:policy(Key,always,#{}) || {Name,Key} <- approvals(),lists:member(Name,Value)]
    end,
    case lists:all(fun(R) -> R=:=ok end,Results) of true -> done;false -> failed end.

%% One already in use stays. Bluetooth before others: a display often has no
%% speaker. The user can still pick another, or change the OS default.
use_speaker(<<"system">>) -> ba_audio_device:choose_speaker(<<>>),done;
use_speaker(<<"external">>) ->
    maybe
        {ok,E} ?= ba_audio_engine:ensure(),
        {ok,#{outputs := [Now|_]=All}} ?= try ba_audio_engine:command(E,#{op => audio_devices}) catch exit:_ -> failed end,
        case external(Now,All) of
            in_use -> done;
            none -> no_external_speaker;
            Id -> ba_audio_device:choose_speaker(Id),done
        end
    else _ -> failed end.
external(#{onboard := false},_) -> in_use;
external(_,All) ->
    Rank=fun(#{bluetooth := true}) -> 1;(#{hdmi := true}) -> 3;(_) -> 2 end,
    case lists:sort([{Rank(O),Id} || #{onboard := false,id := Id}=O <- All,Id=/= <<>>]) of
        [{_,Id}|_] -> Id;
        [] -> none
    end.

text(<<"volume">>,V) -> <<"set the volume to ",(integer_to_binary(V))/binary,"%">>;
text(<<"speaker">>,<<"external">>) -> <<"play on an external speaker">>;
text(<<"speaker">>,_) -> <<"play on its own default speaker">>;
text(<<"preset">>,_) -> <<"switch to the Friendly settings">>;
text(<<"approve">>,Names) -> iolist_to_binary(["always approve ",lists:join(", ",Names)]).

said(<<"done">>,Text) -> <<"agreed to ",Text/binary>>;
said(<<"waiting_for_approval">>,Text) -> <<"is asking its user to ",Text/binary>>;
said(<<"declined">>,Text) -> <<"declined to ",Text/binary>>;
said(<<"refused">>,Text) -> <<"does not accept requests to ",Text/binary>>;
said(<<"no_volume_control">>,_) -> <<"plays on a speaker without a volume control">>;
said(<<"no_external_speaker">>,_) -> <<"has no external speaker it can switch to by itself">>;
said(<<"failed">>,Text) -> <<"could not ",Text/binary>>.
