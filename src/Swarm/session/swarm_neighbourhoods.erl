%% Local, per-Swarm experiments. Only the Session owner changes preferences.
%% Keep caller-supplied names as binaries. No preferences travel on the wire.
-module(swarm_neighbourhoods).
-export([start/1,configure/2,view/1,order/3]).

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
      preferences => maps:get(preferences,S,#{}),ranking => maps:get(ranking,S,#{})}.

configure(Input,#{id := Self}=S) ->
    case parse(Input,Self) of
        error -> {reply,{error,invalid_neighbourhoods},S};
        {ok,Config} ->
            Recommend=maps:get(recommend,Config,false),
            Base=case Recommend of true -> S;false -> maps:remove(exchanges,S) end,
            Next=swarm_spares:configure(Config=/=#{} orelse swarm_settings:app(spare_exchange,false),
                                        Base#{preferences => Config,recommend => Recommend}),
            {reply,{ok,view(Next)},Next}
    end.

parse(Input,Self) ->
    try
        true=maps:without([<<"roles">>,<<"prefer">>,<<"proximity">>,<<"recommend">>],Input)=:=#{},
        Recommend=maps:get(<<"recommend">>,Input,false),
        true=is_boolean(Recommend),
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
        case {Roles,Prefer,map_size(Bands),Recommend} of
            {[],[],0,false} -> {ok,#{}};
            _ -> {ok,#{roles => Parsed,prefer => Prefer,proximity => Bands,recommend => Recommend}}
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

order(Peers,#{preferences := Config,active := Active}=S,Hints) when map_size(Config)>0 ->
    Rows=fun(Ids) -> [swarm_peer_metrics:get(P) || P <- Ids] end,
    Candidates=Rows(Peers),
    {Suggested,Rest}=lists:partition(fun(#{peer := P}) -> lists:member(P,Hints) end,Candidates),
    Ranked=swarm_tman:repair(Rows(maps:keys(Active)),Suggested++Rest,Config),
    Stats=evidence(Candidates,Config,lists:sublist(Peers,2),lists:sublist(Ranked,2)),
    Total=maps:merge_with(fun(_,A,B) -> A+B end,maps:get(ranking,S,#{}),Stats#{hints => length(Suggested)}),
    {Ranked,S#{ranking => Total}};
order(Peers,S,_) -> {Peers,S}.

%% Local counters only. A spare may occur in multiple repair decisions.
%% Compare the actual probe budget with the same unranked sample.
evidence(Rows,#{proximity := Bands,prefer := Preferred},Before,After) ->
    Initial=#{repairs => 1,candidates => length(Rows),choices => flag(length(Rows)>1),
              first_changed => flag(lists:sublist(Before,1)=/=lists:sublist(After,1)),
              pair_changed => flag(lists:sort(Before)=/=lists:sort(After)),
              health => 0,reply => 0,rating => 0,deferred => 0,known => 0},
    lists:foldl(fun(#{peer := P}=R,A) ->
        Health=maps:get(status,R,unknown)=/=unknown,
        Reply=is_integer(maps:get(last_reply_ms,R,unknown)),
        Age=maps:get(availability_ms_ago,R,unknown),
        Rating=is_integer(Age) andalso Age<30000,
        Known=Health orelse Rating orelse is_map_key(P,Bands) orelse lists:member(P,Preferred),
        A#{health := map_get(health,A)+flag(Health),reply := map_get(reply,A)+flag(Reply),
           rating := map_get(rating,A)+flag(Rating),deferred := map_get(deferred,A)+flag(swarm_topology:defer(R)),
           known := map_get(known,A)+flag(Known)}
    end,Initial,Rows).

flag(true) -> 1;
flag(false) -> 0.
