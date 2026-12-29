%% Local control-plane observations. Only the Session gossip owner writes.
%% Neither quiet links nor a protocol refusal count as failed delivery.
-module(swarm_neighbour_health).
-export([get/1,observe/2,forget/1]).
-define(WINDOW,8).
-define(MAX_AGE_MS,60000).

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
    Misses=lists:takewhile(fun({_,V}) -> V=:=timeout end,Samples),
    Status=case Last of timeout -> timeout; _ -> answered end,
    #{miss_ages_ms => [Now-AtMs || {AtMs,_} <- Misses],
      status => Status,sample_ms_ago => Now-At,replies => length(Replies),
      timeouts => length(Samples)-length(Replies),
      last_reply_ms => case Replies of [] -> unknown;[Ms|_] -> Ms end}.
