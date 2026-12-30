%% Local, per-Swarm experiments. Only the Session owner changes preferences.
%% Keep caller-supplied names as binaries. No preferences travel on the wire.
-module(swarm_neighbourhoods).
-export([start/1,configure/2,view/1,order/2]).

%% The Device can supply the same declaration as an API client. A bad
%% experiment must not prevent starting a Swarm.
start(S) ->
    case configure(swarm_settings:app(neighbourhoods,#{}),S) of
        {reply,{ok,_},Next} -> Next;
        {reply,{error,_},_} ->
            logger:warning("Ignoring invalid neighbourhood preferences"),
            swarm_spares:configure(swarm_settings:app(spare_exchange,false),S)
    end.

view(S) ->
    #{avoid => swarm_exclusions:avoided(),exchange => is_map_key(spares,S),
      preferences => maps:get(preferences,S,#{})}.

configure(Input,#{id := Self}=S) ->
    case parse(Input,Self) of
        error -> {reply,{error,invalid_neighbourhoods},S};
        {ok,Config} ->
            Next=swarm_spares:configure(Config=/=#{} orelse swarm_settings:app(spare_exchange,false),
                                        S#{preferences => Config}),
            {reply,{ok,view(Next)},Next}
    end.

parse(Input,Self) ->
    try
        true=maps:without([<<"roles">>,<<"prefer">>,<<"proximity">>],Input)=:=#{},
        Roles=maps:get(<<"roles">>,Input,[]),
        Prefer=maps:get(<<"prefer">>,Input,[]),
        Bands=maps:get(<<"proximity">>,Input,#{}),
        true=is_list(Roles) andalso length(Roles)=<8,
        true=is_list(Prefer) andalso length(Prefer)=<30 andalso length(lists:uniq(Prefer))=:=length(Prefer),
        true=is_map(Bands) andalso map_size(Bands)=<64,
        true=lists:all(fun(P) -> swarm_hex:valid(P,64) andalso P=/=Self end,Prefer++maps:keys(Bands)),
        true=lists:all(fun(D) -> is_integer(D) andalso D>=0 end,maps:values(Bands)),
        Parsed=[role(R) || R <- Roles],
        true=length(lists:usort([Name || #{name := Name} <- Parsed]))=:=length(Parsed),
        case {Roles,Prefer,map_size(Bands)} of
            {[],[],0} -> {ok,#{}};
            _ -> {ok,#{roles => Parsed,prefer => Prefer,proximity => Bands}}
        end
    catch error:_ -> error end.

role(#{<<"name">> := Name,<<"count">> := N,<<"prefer">> := Keys}=Role)
        when is_binary(Name),byte_size(Name)>0,byte_size(Name)=<64,
             is_integer(N),N>0,N=<8,is_list(Keys),length(Keys)>0,length(Keys)=<4 ->
    true=maps:without([<<"name">>,<<"count">>,<<"prefer">>,<<"requires">>],Role)=:=#{},
    Requires=maps:get(<<"requires">>,Role,[]),
    true=is_list(Requires) andalso length(Requires)=<8,
    true=lists:all(fun(K) -> is_binary(K) andalso byte_size(K)>0 andalso byte_size(K)=<64 end,Requires),
    #{name => Name,count => N,prefer => [quality(K) || K <- Keys],requires => Requires}.

quality(<<"proximity">>) -> proximity;
quality(<<"responsiveness">>) -> responsiveness;
quality(<<"reliability">>) -> reliability;
quality(<<"capacity">>) -> capacity.

order(Peers,#{preferences := Config,active := Active}) when map_size(Config)>0 ->
    Rows=fun(Ids) -> [swarm_peer_metrics:get(P) || P <- Ids] end,
    swarm_tman:repair(Rows(maps:keys(Active)),Rows(Peers),Config);
order(Peers,_) -> Peers.
