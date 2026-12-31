%% One recent exchange in each direction per neighbour. Never send scores
%% or assume that a sender's path measurements apply to the recipient.
-module(swarm_recommendations).
-export([sample/5,received/4,hints/2,forget/2,count/2]).
-ifdef(TEST).
-export([select/3]).
-endif.
-define(LIFE,60000).

sample(To,Live,Spare,Now,S) ->
    History=maps:get(exchanges,S,#{}),
    Known=recent({sent,To},Now,History)++recent({received,To},Now,History),
    Rows=[swarm_peer_metrics:get(P) || P <- Live],
    Ids=select(Rows,Spare,Known),
    Random=lists:sublist(Live,3),
    Generic=select(Rows,Spare,[]),
    Stats=[samples]++[sender_changed || Ids=/=lists:sublist(Random++Spare,5)]
                   ++[recipient_changed || Ids=/=Generic],
    Next=lists:foldl(fun count/2,S,Stats),
    {Ids,Next#{exchanges => History#{{sent,To} => {Now+?LIFE,Ids}}}}.

%% The input is shuffled. Keep one random live pick and use the remaining
%% places for exploration. Unknown and equally suitable peers keep that order.
select(Rows,Spare,Known) ->
    Ranked=swarm_topology:rank(Rows,fun(#{peer := P}=R) ->
        {swarm_topology:defer(R),lists:member(P,Known),freshness(R)}
    end),
    Best=[P || #{peer := P} <- lists:sublist(Ranked,2)],
    Random=[P || #{peer := P} <- Rows,not lists:member(P,Best)],
    {Seen,New}=lists:partition(fun(P) -> lists:member(P,Known) end,Spare),
    lists:sublist(Best++lists:sublist(Random,1)++New++Seen,5).

freshness(#{availability := free,availability_ms_ago := Age}) when is_integer(Age),Age<30000 -> 0;
freshness(#{heard_ms_ago := Age}) when is_integer(Age),Age<15000 -> 1;
freshness(_) -> 2.

received(From,Ids,Now,S) ->
    History=maps:get(exchanges,S,#{}),
    S#{exchanges => History#{{received,From} => {Now+?LIFE,Ids}}}.

recent(Key,Now,History) ->
    case maps:get(Key,History,none) of
        {Until,Ids} when Until>Now -> Ids;
        _ -> []
    end.

%% Only a tie-breaker. Older neighbours send random samples in the same format.
hints(Now,#{exchanges := History}) ->
    [swarm_sticky_labels:attach(recommended,P) || {{received,_},{Until,[P|_]}} <- maps:to_list(History),Until>Now];
hints(_,_) -> [].

forget(Peer,#{exchanges := History}=S) ->
    S#{exchanges := maps:without([{sent,Peer},{received,Peer}],History)};
forget(_,S) -> S.

count(Key,S) ->
    Stats=maps:get(ranking,S,#{}),
    S#{ranking => maps:update_with(Key,fun(N) -> N+1 end,1,Stats)}.
