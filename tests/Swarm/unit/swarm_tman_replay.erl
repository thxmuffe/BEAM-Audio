%% Offline only. Rows are unique eligible contacts in control order.
%% The application supplies coarse distance bands relative to the base Device.
%% No contact exchange, live measurements or changes to membership.
-module(swarm_tman_replay).
-export([rank/3]).

rank(_,Rows,[]) -> ids(Rows);
rank(Base,Rows,Preferences) ->
    {Deferred,Ready}=lists:partition(fun swarm_topology:defer/1,Rows),
    select(Base,Ready,Preferences) ++ ids(Deferred).

ids(Rows) -> [P || #{peer := P} <- Rows].

%% Allocate the scarcest role first, recalculating after each allocation.
%% A shortage leaves places for ordinary contacts in their original order.
select(_,Rows,[]) -> ids(Rows);
select(Base,Rows,Roles) ->
    Options=[{Role,candidates(Base,Rows,Role)} || Role <- Roles],
    [{#{count := N}=Role,Choices}|_]=swarm_topology:rank(Options,
        fun({#{count := Count},Pool}) -> length(Pool)/Count end),
    Chosen=lists:sublist(Choices,N),
    ids(Chosen) ++ select(Base,Rows--Chosen,Roles--[Role]).

candidates(Base,Rows,#{prefer := Keys}=Role) ->
    Required=maps:get(requires,Role,[]),
    Scored=[{[quality(K,Base,R) || K <- Keys],R} || R <- Rows,
            Required--maps:get(capabilities,R,[])=:=[]],
    %% Unknown contacts remain available for ordinary selection. Do not
    %% reserve a specialist slot merely because a peer appeared first.
    Known=[Pair || {Scores,_}=Pair <- Scored,
                   Required=/=[] orelse lists:any(fun(V) -> V=/=unknown end,Scores)],
    [R || {_,R} <- swarm_topology:rank(Known,fun({Scores,_}) -> Scores end)].

%% Smaller keys win. Unknown sorts after numeric evidence in Erlang.
quality(proximity,Base,#{peer := Peer}) -> maps:get(Peer,Base,unknown);
quality(responsiveness,_,#{last_reply_ms := Ms}) when is_integer(Ms) -> Ms div 25;
quality(capacity,_,#{capacity := Band}) when is_integer(Band) -> -Band;
quality(reliability,_,#{reliability := Band}) when is_integer(Band) -> -Band;
quality(_,_,_) -> unknown.
