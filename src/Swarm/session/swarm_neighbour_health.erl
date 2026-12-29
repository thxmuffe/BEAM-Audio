%% Local control-plane observations. Only the Session gossip owner writes.
%% Neither quiet links nor a protocol refusal count as failed delivery.
-module(swarm_neighbour_health).
-export([get/1,avoid/1,observe/2,forget/1]).
-define(WINDOW,8).
-define(MAX_AGE_MS,60000).

%% The availability field of the optional neighbour rating is a hint.
%% Never exclude a peer on one missed negotiation or on silence alone.
avoid(Peer) ->
    case ?MODULE:get(Peer) of
        #{status := timeout,timeouts := N} when N>=2 -> true;
        _ ->
            try ets:lookup(swarm_session_scope:table(swarm_gossip),{Peer,Peer,<<"rating">>}) of
                [{_,#{value := #{<<"availability">> := Code}}}] ->
                    lists:nth(Code+1,swarm_load:availability_codes())=:=busy;
                _ -> false
            catch error:badarg -> false end
    end.

%% Read without waiting for the gossip process. Ages use the local clock.
get(Peer) ->
    Table=swarm_session_scope:table(swarm_gossip),
    try
        Heard=ets:lookup_element(Table,{heard,Peer},2,unknown),
        Samples=ets:lookup_element(Table,{health,Peer},2,[]),
        Now=now_ms(),
        Age=case Heard of unknown -> unknown; _ -> Now-Heard end,
        (summary(recent(Samples,Now),Now))#{heard_ms_ago => Age}
    catch error:badarg -> #{heard_ms_ago => unknown,status => unknown} end.

%% Time to process a signed answer includes local scheduling and remote work.
-spec observe(binary(),timeout | non_neg_integer()) -> ok.
observe(Peer,Outcome) ->
    Table=swarm_session_scope:table(swarm_gossip),
    Key={health,Peer},Now=now_ms(),
    Old=ets:lookup_element(Table,Key,2,[]),
    ets:insert(Table,{Key,[{Now,Outcome}|lists:sublist(Old,?WINDOW-1)]}),ok.

forget(Peer) ->
    ets:delete(swarm_session_scope:table(swarm_gossip),{health,Peer}),ok.

now_ms() -> erlang:monotonic_time(millisecond).
recent(Samples,Now) -> [S || {At,_}=S <- Samples,Now-At < ?MAX_AGE_MS].

summary([],_) -> #{status => unknown};
summary([{At,Last}|_]=Samples,Now) ->
    Replies=[Ms || {_,Ms} <- Samples,is_integer(Ms)],
    Status=case Last of timeout -> timeout; _ -> answered end,
    #{status => Status,sample_ms_ago => Now-At,replies => length(Replies),
      timeouts => length(Samples)-length(Replies),
      last_reply_ms => case Replies of [] -> unknown;[Ms|_] -> Ms end}.
