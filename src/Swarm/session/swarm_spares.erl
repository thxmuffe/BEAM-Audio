%% Experimental HyParView-style passive view. Only the Session owner keeps it.
%% A sample is a hint, never a membership, route or permission.
-module(swarm_spares).
-export([configure/2,tick/1,valid/1,learn/4,prepare/2,remove/2,sample/2,received/5,probe/2,admitted/2]).

-define(LIMIT,30).
-define(LIFE_MS,120000).
-define(SAMPLE,5).

configure(true,#{spares := _}=S) -> S;
configure(true,S) -> schedule(rand:uniform(5000),S#{spares => []});
configure(false,#{spare_timer := Ref}=S) ->
    erlang:cancel_timer(Ref),maps:without([spare_timer,spares],S);
configure(false,S) -> S.

schedule(Ms,S) -> S#{spare_timer => erlang:start_timer(Ms,self(),exchange_spares)}.

tick(#{spares := _,present := Present}=S) ->
    Next=schedule(10000+rand:uniform(5000),prune(erlang:monotonic_time(millisecond),S)),
    Allowed=[P || P <- Present,not swarm_exclusions:neighbour_blocked(P)],
    case pick(1,Allowed) of
        [To] ->
            Spare=[P || {P,_} <- maps:get(spares,Next),not swarm_exclusions:neighbour_blocked(P)],
            {Ids,Sent}=case Next of
                #{recommend := true} ->
                    swarm_recommendations:sample(To,pick(length(Allowed),Allowed--[To]),
                        pick(length(Spare),Spare),erlang:monotonic_time(millisecond),Next);
                _ -> {sample(Allowed--[To],Spare),Next}
            end,
            [swarm_gossip:spares(To,Ids) || Ids=/=[]],
            Sent;
        [] -> Next
    end.

received(From,Ids,Now,Blocked,S) ->
    Next=learn(Ids,Now,Blocked,S),
    case Next of
        #{recommend := true} -> swarm_recommendations:received(From,Ids,Now,Next);
        _ -> Next
    end.

%% Include live contacts so the view can replenish itself after churn.
sample(Live,Spare) ->
    Active=pick(3,Live),
    Active++pick(?SAMPLE-length(Active),Spare).

pick(N,Peers) ->
    [P || {_,P} <- lists:sublist(lists:sort([{rand:uniform(),P} || P <- Peers]),N)].

valid(Ids) when is_list(Ids),length(Ids)>0,length(Ids)=< ?SAMPLE ->
    true=length(Ids)=:=length(lists:usort(Ids)),
    true=lists:all(fun(P) -> swarm_hex:valid(P,64) end,Ids),ok.

learn(Ids,Now,Blocked,#{id := Self,active := Active,spares := Old}=S) ->
    Fresh=[{P,Now+?LIFE_MS} || P <- Ids,P=/=Self,not is_map_key(P,Active),not Blocked(P)],
    Rest=[E || {P,Until}=E <- Old,Until>Now,not lists:keymember(P,1,Fresh)],
    S#{spares := lists:sublist(Fresh++Rest,?LIMIT)}.

prune(Now,#{active := Active,spares := Old,failed := Failed}=S) ->
    S#{spares := [{P,Until} || {P,Until} <- Old,Until>Now,not is_map_key(P,Active),
                              maps:get(P,Failed,Now)=<Now]}.

%% Only repairs get a head start. Normal selection rechecks exclusions,
%% admission and the original deadline, then performs the usual lookup.
prepare(Now,#{searched := true,spares := _,startup := Start}=S) ->
    #{spares := Spare}=Next=prune(Now,S),
    Random=pick(length(Spare),[P || {P,_} <- Spare]),
    Hints=swarm_recommendations:hints(Now,Next),
    {Order,Measured}=swarm_neighbourhoods:order(Random,Next,Hints),
    Queue=lists:sublist(Order,2),
    Measured#{startup := Start#{queue := Queue,spare_choices => Queue}};
prepare(_,S) -> S.

remove(P,#{spares := Old}=S) -> S#{spares := lists:keydelete(P,1,Old)};
remove(_,S) -> S.

%% Count actual spare probes and subsequent admissions within this search.
probe(Peer,#{startup := #{spare_choices := Choices}=Start}=S) ->
    case lists:member(Peer,Choices) of
        true ->
            Probed=[Peer|maps:get(probed_spares,Start,[])],
            swarm_recommendations:count(spare_probes,S#{startup := Start#{
                spare_choices := lists:delete(Peer,Choices),probed_spares => Probed}});
        false -> S
    end;
probe(_,S) -> S.

admitted(Peer,#{startup := #{probed_spares := Peers}=Start}=S) ->
    case lists:member(Peer,Peers) of
        true -> swarm_recommendations:count(spare_admissions,
                    S#{startup := Start#{probed_spares := lists:delete(Peer,Peers)}});
        false -> S
    end;
admitted(_,S) -> S.
