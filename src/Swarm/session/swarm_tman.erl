%% Pure ranking. The caller supplies eligible rows in control order.
-module(swarm_tman).
-export([rank/3,repair/3,propose/3,proposals/3]).

%% Allocate existing neighbours first. Do not keep trying to fill a role
%% already covered, or count one neighbour towards several quotas.
repair(Active,Rows,#{roles := Roles,prefer := Preferred,proximity := Base}) ->
    {_,Missing}=allocate(Base,healthy(Active),Roles),
    {Deferred,Ready}=lists:partition(fun swarm_topology:defer/1,Rows),
    {Order,_}=allocate(Base,Ready,Missing),
    First=[P || P <- Preferred,lists:member(P,Order)],
    First ++ (Order--First) ++ ids(Deferred).

healthy(Rows) -> [R || R <- Rows,not swarm_topology:defer(R)].

rank(_,Rows,[]) -> ids(Rows);
rank(Base,Rows,Preferences) ->
    repair([],Rows,#{roles => Preferences,prefer => [],proximity => Base}).

ids(Rows) -> [P || #{peer := P} <- Rows].

%% Allocate the scarcest role first, recalculating after each allocation.
%% A shortage leaves places for ordinary contacts in their original order.
allocate(_,Rows,[]) -> {ids(Rows),[]};
allocate(Base,Rows,Roles) ->
    Options=[{Role,candidates(Base,Rows,Role)} || Role <- Roles],
    [{#{count := N}=Role,Choices}|_]=swarm_topology:rank(Options,
        fun({#{count := Count},Pool}) -> length(Pool)/Count end),
    Chosen=lists:sublist(Choices,N),
    {Rest,Missing}=allocate(Base,Rows--Chosen,Roles--[Role]),
    Left=N-length(Chosen),
    {ids(Chosen)++Rest,[Role#{count := Left} || Left>0]++Missing}.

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
quality(reliability,_,#{replies := R,timeouts := T}) when R+T>0 -> -(10*R div (R+T));
quality(_,_,_) -> unknown.

%% Strict proximity improvements, in stable rank order.
propose(Bands,Current,Candidates) ->
    case proposals(Bands,Current,Candidates) of
        [] -> null;
        [First|_] -> First
    end.

proposals(_,[],_) -> [];
proposals(_,_,[]) -> [];
proposals(Bands,Current,Candidates) ->
    Rows=[#{peer => P} || P <- Current]++Candidates,
    Ranked=rank(Bands,Rows,[#{count => length(Rows),prefer => [proximity]}]),
    {Incumbents,Alternatives}=lists:partition(fun(P) -> lists:member(P,Current) end,Ranked),
    From=lists:last(Incumbents),
    Old=maps:get(From,Bands),
    [#{from => From,to => To,old_band => Old,new_band => maps:get(To,Bands)}
     || To <- Alternatives,maps:get(To,Bands)<Old].
