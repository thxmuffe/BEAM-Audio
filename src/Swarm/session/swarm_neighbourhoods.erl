%% Local, per-Swarm experiments. Only the Session owner changes preferences.
%% Keep caller-supplied names as binaries. No preferences travel on the wire.
-module(swarm_neighbourhoods).
-export([start/1,configure/2,view/1,order/3,formation/2]).

%% The Device can supply the same declaration as an API client. A bad
%% experiment must not prevent starting a Swarm.
start(S) ->
    case configure(swarm_settings:app(neighbourhoods,#{}),S) of
        {reply,{ok,_},Next} -> Next;
        {reply,{error,_},_} ->
            logger:warning("Ignoring invalid neighbourhood preferences"),
            swarm_spares:configure(swarm_settings:app(spare_exchange,false),S)
    end.

view(#{preferences := #{observe_proximity := Bands}}=S) ->
    (summary(S))#{observation => observe(Bands,S)};
view(S) -> summary(S).

summary(S) ->
    #{avoid => swarm_exclusions:avoided(),exchange => is_map_key(spares,S),
      preferences => maps:get(preferences,S,#{}),ranking => maps:get(ranking,S,#{})}.

configure(Input,#{id := Self}=S) ->
    case parse(Input,Self) of
        error -> {reply,{error,invalid_neighbourhoods},S};
        {ok,Config} ->
            Recommend=maps:get(recommend,Config,false),
            Base=case Recommend of true -> S;false -> maps:remove(exchanges,S) end,
            Repair=Config=/=#{} andalso not is_map_key(observe_proximity,Config) andalso not maps:get(formation_only,Config,false),
            Next=swarm_spares:configure(Repair orelse swarm_settings:app(spare_exchange,false),
                                        Base#{preferences => Config,recommend => Recommend}),
            {reply,{ok,view(Next)},Next}
    end.

parse(#{<<"observe_proximity">> := Bands}=Input,Self) when map_size(Input)=:=1 ->
    case parse(#{<<"proximity">> => Bands},Self) of
        {ok,#{proximity := Bands}} -> {ok,#{observe_proximity => Bands}};
        _ -> error
    end;
parse(Input,Self) ->
    try
        true=maps:without([<<"roles">>,<<"prefer">>,<<"proximity">>,<<"recommend">>,<<"formation_only">>],Input)=:=#{},
        Recommend=maps:get(<<"recommend">>,Input,false),
        Formation=maps:get(<<"formation_only">>,Input,false),
        true=is_boolean(Formation) andalso is_boolean(Recommend) andalso not (Formation andalso Recommend),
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
        case {Roles,Prefer,map_size(Bands),Recommend,Formation} of
            {[],[],0,false,false} -> {ok,#{}};
            _ -> {ok,#{roles => Parsed,prefer => Prefer,proximity => Bands,recommend => Recommend,formation_only => Formation}}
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

%% Rank only the first nonempty Reception queue. Preserve the remaining
%% control order on ties and leave retries and repair to the existing policy.
formation(Now,#{preferences := #{formation_only := true}=Config,searched := false,
            active := Active,startup := #{tried := [],queue := [_|_]=Peers,until := Until}=Start}=S)
        when map_size(Active)=:=0,Now<Until ->
    Rows=[swarm_peer_metrics:get(P) || P <- Peers],
    Ranked=swarm_tman:repair([],Rows,Config),
    N=case swarm_neighbour_policy:initial_groups(Now,S) of
        none -> 1;
        {Roots,_} -> length(Roots)
    end,
    Selected=lists:sublist(Ranked,N),
    Stats=observations(Rows,Config,#{}),
    Changed=lists:sublist(Peers,N)=/=Selected,
    S#{startup := Start#{queue := Selected++(Peers--Selected)},
       ranking => #{formations => 1,candidates => length(Peers),known => maps:get(known,Stats),
                    choices => flag(length(Peers)>1),roots_changed => flag(Changed)}};
formation(_,S) -> S.

order(Peers,#{preferences := #{observe_proximity := _}}=S,_) -> {Peers,S};
order(Peers,#{preferences := #{formation_only := true}}=S,_) -> {Peers,S};
order(Peers,#{preferences := Config,active := Active}=S,Hints) when map_size(Config)>0 ->
    Rows=fun(Ids) -> [swarm_peer_metrics:get(P) || P <- Ids] end,
    Candidates=Rows(Peers),
    {Suggested,Rest}=lists:partition(fun(#{peer := P}) -> lists:member({recommended,P},Hints) end,Candidates),
    Ranked=swarm_tman:repair(Rows(maps:keys(Active)),Suggested++Rest,Config),
    Stats=evidence(Candidates,Config,lists:sublist(Peers,2),lists:sublist(Ranked,2)),
    Total=maps:merge_with(fun(_,A,B) -> A+B end,maps:get(ranking,S,#{}),Stats#{hints => length(Suggested)}),
    {Ranked,S#{ranking => Total}};
order(Peers,S,_) -> {Peers,S}.

%% Local counters only. A spare may occur in multiple repair decisions.
%% Compare the actual probe budget with the same unranked sample.
evidence(Rows,Config,Before,After) ->
    Initial=#{repairs => 1,candidates => length(Rows),choices => flag(length(Rows)>1),
              first_changed => flag(lists:sublist(Before,1)=/=lists:sublist(After,1)),
              pair_changed => flag(lists:sort(Before)=/=lists:sort(After))},
    observations(Rows,Config,Initial).

observations(Rows,#{proximity := Bands,prefer := Preferred},Counts) ->
    Initial=Counts#{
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

%% A diagnostic read only. The distance map describes contacts, never discovers them.
%% It includes what an offline replay needs to try neighbour swaps.
observe(Bands,#{active := Active,target := Target,startup := done}=S)
        when map_size(Active)>=Target ->
    Outside=swarm_outside_link:peer(S),
    Current=[P || P <- maps:keys(Active),P=/=Outside,is_map_key(P,Bands)],
    Options=[P || P <- swarm_neighbours:contacts(S),not is_map_key(P,Active),
                  is_map_key(P,Bands),not swarm_exclusions:neighbour_blocked(P)],
    Rows=[R || P <- Options,R <- [swarm_peer_metrics:get(P)],not swarm_topology:defer(R)],
    %% Evaluate hypothetical incoming requests even if the sender is not
    %% in our own contact list. Never use these IDs for outgoing discovery.
    Eligible=[P || P <- maps:keys(Bands),not is_map_key(P,Active),
                   not swarm_exclusions:neighbour_blocked(P)],
    Incoming=[R || P <- Eligible,R <- [swarm_peer_metrics:get(P)],not swarm_topology:defer(R)],
    Better=[P || #{to := P} <- swarm_tman:proposals(Bands,Current,Incoming)],
    Choices=lists:sublist(swarm_tman:proposals(Bands,Current,Rows),3),
    First=case Choices of [] -> null;[H|_] -> H end,
    (links(S))#{candidates => length(Rows),proposal => First,choices => Choices,
      contacts => [P || #{peer := P} <- Rows],eligible => Eligible,better => Better};
observe(Bands,S) ->
    %% Too few neighbours to change any, but another Device's swap may involve this one.
    Eligible=[P || P <- maps:keys(Bands),not is_map_key(P,maps:get(active,S)),
                   not swarm_exclusions:neighbour_blocked(P)],
    (links(S))#{candidates => 0,proposal => null,choices => [],contacts => [],
                eligible => Eligible,better => []}.

links(#{active := Active}=S) ->
    #{active => maps:keys(Active),outside => swarm_outside_link:peer(S),
      slots => swarm_neighbour_policy:free_slots(S),busy => swarm_load:busy(),
      in_use => swarm_link_use:peers()}.
