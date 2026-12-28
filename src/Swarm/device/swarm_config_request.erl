%% A signed settings request lasts an hour. Each receiver uses its own
%% approval policy. Only the configured application interprets the change.
-module(swarm_config_request).
-behaviour(swarm_gossip_owners).
-export([ask/1,answer/2,report/3,gossip_topic/1,gossip_event/1]).
-callback authorize(binary(),map()) -> ok | {error,binary()}.
-callback valid(binary(),term()) -> boolean().
-callback valid_status(binary()) -> boolean().
-callback text(binary(),term()) -> binary().
-callback said(binary(),binary()) -> binary().
-callback apply_change(binary(),binary(),term(),binary()) -> atom().
-define(LIFETIME,3600000).

policy() -> swarm_settings:component(config_policy).

%% Typing a command gives local consent. Peers decide independently.
-spec ask({binary(),term()}) -> ok | {error,binary()}.
ask({Kind,Value}) ->
    case swarm_session:published_status() of
        #{state := authorized,id := Self}=Session ->
            Policy=policy(),
            case Policy:authorize(Kind,Session) of
                {error,_}=Error -> Error;
                ok ->
                    Id=swarm_hex:random(16),
                    swarm_gossip:promise(topic(Kind),#{<<"id">> => Id,<<"value">> => Value}),
                    notice(Self,Policy:text(Kind,Value)),
                    _=swarm_session_scope:spawn(fun() -> apply_here(Self,Kind,Value,Id) end),ok
            end;
        _ -> {error,<<"Join a Session before using Chat.">>}
    end.

notice(From,Text) ->
    swarm_chat:notice(config_request,From,<<"asks every Device to ",Text/binary>>,info).

topic(Kind) -> <<"config_request:",Kind/binary>>.
gossip_topic(<<"config_request:",Kind/binary>>) ->
    {config_request,promise,?LIFETIME,fun(#{<<"id">> := Id,<<"value">> := V}=R) when map_size(R)=:=2 ->
        true=swarm_hex:valid(Id,32),true=(policy()):valid(Kind,V),ok end};
gossip_topic(<<"config_result:",Kind/binary>>) ->
    {config_result,result,?LIFETIME,fun(#{<<"value">> := V,<<"status">> := S}=R) when map_size(R)=:=2 ->
        Policy=policy(),true=Policy:valid(Kind,V),true=Policy:valid_status(S),ok end};
gossip_topic(_) -> undefined.

%% Asking may wait on the settings owner, so not in the gossip process.
gossip_event({delivered,#{author := A,topic := <<"config_request:",Kind/binary>>,value := #{<<"id">> := Id,<<"value">> := V},revision := At}}) ->
    case swarm_session:published_status() of
        #{id := A} -> ok;
        _ -> _=swarm_session_scope:spawn(fun() -> hear(A,Kind,V,Id,At) end),ok
    end;
gossip_event({delivered,#{author := A,topic := <<"config_result:",Kind/binary>>,value := #{<<"value">> := V,<<"status">> := S}}}) ->
    Policy=policy(),
    swarm_chat:notice(config_request,A,Policy:said(S,Policy:text(Kind,V)),info);
gossip_event(_) -> ok.

%% Each request counts once, also after a restart.
hear(From,Kind,Value,Id,At) ->
    Left=?LIFETIME-max(0,erlang:system_time(millisecond)-At),
    case Left>0 andalso not lists:member(Id,done()) andalso not swarm_exclusions:blocked(From) of
        false -> ok;
        true ->
            Text=(policy()):text(Kind,Value),
            notice(From,Text),
            Action=#{id => Id,kind => Kind,value => Value,wants => Text,scope => swarm_session_scope:current(),
                     deadline => erlang:monotonic_time(millisecond)+Left},
            case swarm_requests:approve(config_requests,From,Action) of
                ok -> apply_here(From,Kind,Value,Id);
                {error,waiting_for_approval} -> report(From,{Kind,Value},waiting_for_approval);
                {error,_} -> done(Id),report(From,{Kind,Value},refused)
            end
    end.

%% The user's answer under the bell.
answer(Id,Allow) ->
    case swarm_device_config:answer_action(config_requests,Id,Allow) of
        {ok,#{scope := Scope,from := From,kind := Kind,value := Value}} ->
            swarm_session_scope:run(Scope,fun() ->
                case Allow of
                    true -> _=swarm_session_scope:spawn(fun() -> apply_here(From,Kind,Value,Id) end),ok;
                    false -> done(Id),report(From,{Kind,Value},declined)
                end
            end);
        Error -> Error
    end.

%% Record acceptance before invoking the application, including deferred work.
apply_here(From,Kind,Value,Id) ->
    done(Id),
    case (policy()):apply_change(From,Kind,Value,Id) of
        pending -> ok;
        Status -> report(From,{Kind,Value},Status)
    end.

done() -> swarm_settings:get(config_requests_done,[]).
done(Id) -> swarm_settings:update(config_requests_done,fun(Ids) -> lists:sublist([Id|lists:delete(Id,Ids)],50) end,[]).

%% To the one who asked; this Device's own request needs no answer.
report(From,{Kind,Value},Status) ->
    case swarm_session:published_status() of
        #{id := From} -> ok;
        _ -> swarm_gossip:observe(From,<<"config_result:",Kind/binary>>,#{<<"value">> => Value,<<"status">> => atom_to_binary(Status)})
    end.
