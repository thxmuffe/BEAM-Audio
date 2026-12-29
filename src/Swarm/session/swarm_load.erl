%% Session-local admission signal. The gossip owner samples its own timer
%% and the longest lane mailbox. No synchronous call to an overloaded worker.
-module(swarm_load).
-export([schedule/0,sample/2,inputs/0,availability_codes/0,availability/2,busy/0]).
-define(TICK_MS,3000).

schedule() ->
    Due=erlang:monotonic_time(millisecond)+?TICK_MS,
    erlang:send_after(?TICK_MS,self(),{sample_load,Due}).

sample(Due,S) ->
    Late=max(0,erlang:monotonic_time(millisecond)-Due),
    Recent=lists:sublist([Late|maps:get(load_lags,S,[])],5),
    Inputs=#{lag => lists:max(Recent),queue => swarm_gossip_owners:longest_queue()},
    Next=erlang:monotonic_time(millisecond)+?TICK_MS,
    ets:insert(swarm_gossip_table:table(),{load,Next,Inputs}),
    S#{load_lags => Recent}.

inputs() ->
    try ets:lookup(swarm_gossip_table:table(),load) of
        [{load,Due,#{lag := Lag}=Inputs}] ->
            %% Other workers can still refuse work when gossip stops running.
            Inputs#{lag := max(Lag,erlang:monotonic_time(millisecond)-Due)};
        [] -> #{lag => 0,queue => 0}
    catch error:badarg -> #{lag => 0,queue => 0} end.

%% Stable wire ordering, also used by the optional rating publisher.
availability_codes() -> [free,working,busy].

availability(Lag,Queue) ->
    if Lag<100,Queue<100 -> free;Lag<500,Queue<1000 -> working;true -> busy end.

busy() ->
    #{lag := Lag,queue := Queue}=inputs(),
    availability(Lag,Queue)=:=busy.
