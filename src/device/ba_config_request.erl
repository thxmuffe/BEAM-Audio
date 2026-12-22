%% Requests to every Device to change its own settings: `/friendly`,
%% `/volume 85%`, `/speaker external` and `/config auto-approve: calibration,
%% speaker` in Chat.
%%
%% The one who asks promises the request for an hour, so a phone that slept
%% still hears it. Each Device then decides by its own choice for
%% config_requests: Always applies it, Ask puts it under the bell, No refuses.
%% Its answer goes to the one who asked. Nobody can ask for the microphone,
%% for rights or for config_requests itself: those stay with each user.
-module(ba_config_request).
-behaviour(ba_gossip_owners).
-export([ask/1,answer/2,report/3,approvals/0]).
-export([gossip_topic/1,gossip_event/1]).
-ifdef(TEST).
-export([external/2]).
-endif.
-define(LIFETIME,3600000).
-define(STATUSES,[<<"done">>,<<"waiting_for_approval">>,<<"declined">>,<<"refused">>,<<"no_volume_control">>,
                   <<"no_external_speaker">>,<<"failed">>]).

%% What `/config auto-approve` may name, and the choice it sets to Always.
approvals() ->
    [{<<"calibration">>,calibration},{<<"speaker">>,speaker},{<<"inspection">>,inspect},
     {<<"location">>,location},{<<"processing">>,dsp}].

%% Kind is <<"volume">>, <<"speaker">>, <<"preset">> or <<"approve">>. Whoever is on
%% air may ask where it plays; the rest takes the right to give rights. Typing it is this
%% Device's own consent, so here it applies at once.
-spec ask({binary(),term()}) -> ok | {error,binary()}.
ask({Kind,Value}) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self,grant_holders := Hosts,privileges := Mine} ->
            case lists:member(Self,Hosts) orelse (Kind=:= <<"speaker">> andalso ba_privileges:has(on_air,Mine)) of
                false -> {error,<<"Only a Device that can give rights can ask everyone to change settings.">>};
                true ->
                    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
                    ba_gossip:promise(topic(Kind),#{<<"id">> => Id,<<"value">> => Value}),
                    ba_chat:notice(config_request,Self,<<"asks every Device to ",(text(Kind,Value))/binary>>,info),
                    _=ba_session_scope:spawn(fun() -> apply_here(Self,Kind,Value,Id) end),ok
            end;
        _ -> {error,<<"Join a Session before using Chat.">>}
    end.

topic(Kind) -> <<"config_request:",Kind/binary>>.
gossip_topic(<<"config_request:",Kind/binary>>) ->
    {config_request,promise,?LIFETIME,fun(#{<<"id">> := Id,<<"value">> := V}=R) when map_size(R)=:=2 ->
        true=ba_hex:valid(Id,32),true=valid(Kind,V),ok end};
gossip_topic(<<"config_result:",Kind/binary>>) ->
    {config_result,result,?LIFETIME,fun(#{<<"value">> := V,<<"status">> := S}=R) when map_size(R)=:=2 ->
        true=valid(Kind,V),true=lists:member(S,?STATUSES),ok end};
gossip_topic(_) -> undefined.

valid(<<"volume">>,V) -> is_integer(V) andalso V>=1 andalso V=<100;
valid(<<"speaker">>,V) -> V=:= <<"external">> orelse V=:= <<"system">>;
valid(<<"preset">>,V) -> V=:= <<"friendly">>;
valid(<<"approve">>,V) ->
    is_list(V) andalso V=/=[] andalso length(V)=<length(approvals()) andalso
        lists:all(fun(N) -> lists:keymember(N,1,approvals()) end,V);
valid(_,_) -> false.

%% Asking may wait on the settings owner, so not in the gossip process.
gossip_event({delivered,#{author := A,topic := <<"config_request:",Kind/binary>>,value := #{<<"id">> := Id,<<"value">> := V},revision := At}}) ->
    case ba_session:published_status() of
        #{id := A} -> ok;
        _ -> _=ba_session_scope:spawn(fun() -> hear(A,Kind,V,Id,At) end),ok
    end;
gossip_event({delivered,#{author := A,topic := <<"config_result:",Kind/binary>>,value := #{<<"value">> := V,<<"status">> := S}}}) ->
    ba_chat:notice(config_request,A,said(S,text(Kind,V)),info);
gossip_event(_) -> ok.

%% Each request counts once, also after a restart.
hear(From,Kind,Value,Id,At) ->
    Left=?LIFETIME-max(0,erlang:system_time(millisecond)-At),
    case Left>0 andalso not lists:member(Id,done()) andalso not ba_exclusions:blocked(From) of
        false -> ok;
        true ->
            ba_chat:notice(config_request,From,<<"asks every Device to ",(text(Kind,Value))/binary>>,info),
            Action=#{id => Id,kind => Kind,value => Value,wants => text(Kind,Value),scope => ba_session_scope:current(),
                     deadline => erlang:monotonic_time(millisecond)+Left},
            case ba_requests:approve(config_requests,From,Action) of
                ok -> apply_here(From,Kind,Value,Id);
                {error,waiting_for_approval} -> report(From,{Kind,Value},waiting_for_approval);
                {error,_} -> done(Id),report(From,{Kind,Value},refused)
            end
    end.

%% The user's answer under the bell.
answer(Id,Allow) ->
    case ba_device_config:answer_action(config_requests,Id,Allow) of
        {ok,#{scope := Scope,from := From,kind := Kind,value := Value}} ->
            ba_session_scope:run(Scope,fun() ->
                case Allow of
                    true -> _=ba_session_scope:spawn(fun() -> apply_here(From,Kind,Value,Id) end),ok;
                    false -> done(Id),report(From,{Kind,Value},declined)
                end
            end);
        Error -> Error
    end.

%% The handler moves the volume, now or once the app is in front, and reports.
apply_here(From,<<"volume">>,V,Id) ->
    done(Id),gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{asked_volume,From,V,Id});
apply_here(From,<<"speaker">>,To,Id) ->
    done(Id),report(From,{<<"speaker">>,To},use_speaker(To));
apply_here(From,Kind,Value,Id) ->
    done(Id),
    Results=case Kind of
        <<"preset">> -> [ba_device_config:preset(friendly,#{})];
        <<"approve">> -> [ba_device_config:policy(Key,always,#{}) || {Name,Key} <- approvals(),lists:member(Name,Value)]
    end,
    report(From,{Kind,Value},case lists:all(fun(R) -> R=:=ok end,Results) of true -> done;false -> failed end).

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
    case lists:sort([{Rank(O),Id} || #{onboard := false,id := Id}=O <- All,Id=/= <<>>,Id=/= <<"ios">>]) of
        [{_,Id}|_] -> Id;
        [] -> none
    end.

done() -> ba_settings:get(config_requests_done,[]).
done(Id) -> ba_settings:update(config_requests_done,fun(Ids) -> lists:sublist([Id|lists:delete(Id,Ids)],50) end,[]).

%% To the one who asked; this Device's own request needs no answer.
report(From,{Kind,Value},Status) ->
    case ba_session:published_status() of
        #{id := From} -> ok;
        _ -> ba_gossip:observe(From,<<"config_result:",Kind/binary>>,#{<<"value">> => Value,<<"status">> => atom_to_binary(Status)})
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
