%% On-demand summaries of ExICE's public stats, outside the path owner.
%% No credentials, candidate addresses or process internals cross Inspect.
-module(swarm_ice_diagnostics).
-export([snapshot/1]).
-ifdef(TEST).
-export([summary/1]).
-endif.

snapshot(Agent) ->
    try summary('Elixir.ExICE.ICEAgent':get_stats(Agent,100))
    catch exit:_ -> #{error => unavailable};
          %% Also used when a failed path is logged: never crash the path owner.
          error:_ -> #{error => unreadable} end.

summary(Stats) ->
    Pairs=maps:get(candidate_pairs,Stats,[]),
    Local=maps:get(local_candidates,Stats,[]),Remote=maps:get(remote_candidates,Stats,[]),
    Counts=[requests_sent,requests_received,responses_sent,responses_received,
            non_symmetric_responses_received],
    Useful=[P || P <- Pairs,maps:get('valid?',P,false)],
    Selected=lists:sublist(lists:sort(fun(A,B) ->
        {maps:get('nominated?',A,false),maps:get(priority,A,0)}>
        {maps:get('nominated?',B,false),maps:get(priority,B,0)} end,Useful),4),
    (maps:with([state,role,packets_sent,packets_received,bytes_sent,bytes_received,
                unmatched_requests,selected_candidate_pair_changes],Stats))#{
        local_candidates => counts([candidate(C) || C <- Local]),
        remote_candidates => counts([candidate(C) || C <- Remote]),
        pair_states => counts([maps:get(state,P) || P <- Pairs]),
        valid_pairs => length([P || P <- Pairs,maps:get('valid?',P,false)]),
        checks => maps:from_list([{K,lists:sum([maps:get(K,P,0) || P <- Pairs])} || K <- Counts]),
        working_pairs => [pair(P,Remote) || P <- Selected]}.

counts(Values) -> lists:foldl(fun(V,A) -> maps:update_with(V,fun(N) -> N+1 end,1,A) end,#{},Values).
candidate(#{type := Type,address := Address,transport := Transport}) ->
    Family=case Address of
        {_,_,_,_} -> ipv4;
        {_,_,_,_,_,_,_,_} -> ipv6;
        _ -> hostname
    end,
    iolist_to_binary([atom_to_binary(Type),$:,atom_to_binary(Transport),$:,atom_to_binary(Family)]).
%% ExICE 0.16.1 recreates local candidate IDs in get_stats and leaves its public
%% per-pair data counters at defaults. Report only usable fields; top-level
%% packet/byte totals are the actual data counters.
pair(P,Remote) ->
    (maps:with([state,'valid?',requests_sent,requests_received,responses_sent,responses_received],P))#{
        remote => find_candidate(maps:get(remote_cand_id,P),Remote)}.
find_candidate(Id,Candidates) ->
    case [C || #{id := I}=C <- Candidates,I=:=Id] of [C] -> candidate(C);_ -> unknown end.
