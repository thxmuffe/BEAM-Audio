%% Pure decisions over the Session owner's neighbour state. The caller
%% checks exclusions and link health and performs the selected action.
-module(swarm_neighbour_policy).
-export([available/2,release/2,path_down/2]).

%% Leave room for incoming neighbours after our own search ends. Crossed
%% requests for the same peer share one slot, even at capacity.
-spec available(binary(),map()) -> boolean().
available(Peer,#{active := Active,target := Target,startup := Start}) ->
    Requested=case Start of #{requested := R} -> R;_ -> #{} end,
    is_map_key(Peer,Active) orelse is_map_key(Peer,Requested) orelse
        map_size(Active)+map_size(Requested)<2*Target.

release(Peer,#{startup := #{requested := Requested,ready := Ready}=Start}=S) ->
    S#{startup := Start#{requested := maps:remove(Peer,Requested),ready := lists:delete(Peer,Ready)}};
release(_,S) -> S.

%% Losing the current probe advances this search. Only a lost active
%% neighbour can start another search once the previous one has finished.
-spec path_down(binary(),map()) -> {map(),advance | search | offer}.
path_down(Peer,#{active := Active}=S) ->
    Remaining=maps:remove(Peer,Active),
    Next=release(Peer,S#{active := Remaining}),
    case Next of
        #{startup := #{contact := {Peer,_,_}}=Start} ->
            {Next#{startup := Start#{contact := undefined}},advance};
        #{startup := done,target := Target} when is_map_key(Peer,Active),map_size(Remaining)<Target ->
            {Next,search};
        _ -> {Next,offer}
    end.
