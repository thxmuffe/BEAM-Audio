%% Kept promises: one rule for every promise others act on (DESIGN "kept
%% promises").
%%   - A Device that depends on another's promise and finds it not kept (it
%%     cannot open that Device's stream, say) observes so once, naming the
%%     promise's revision (kept/3). Finding it kept is observed too.
%%   - The observation is addressed to the promise's author, so every Device
%%     keeps it and only the author acts on it: the part of the author that
%%     keeps that promise answers by promising again (swarm_gossip:renew/2, as
%%     SWIM refutes a suspicion) or by promising otherwise.
%%   - Unanswered for ?LAPSE_MS, the promise has lapsed (lapsed/2): every Device
%%     stops acting on it and cleans up its own side. Nobody deletes it or
%%     speaks for its author; the author's next revision revives it.
-module(swarm_gossip_promises).
-export([kept/3,lapsed/2,lapsed/3,lapse_delay/3]).
%% How long "not kept" about a promise stands unanswered before it lapses:
%% the earliest that distributed Erlang declares a silent node down
%% (net_ticktime 60 s, checked every 15 s: down after 45-75 s).
-define(LAPSE_MS,45000).

%% This Device's observation that Author's current promise on Topic was kept or not.
-spec kept(binary(),binary(),boolean()) -> ok.
kept(Author,Topic,Kept) ->
    case promise_revision(Author,Topic) of
        undefined -> ok;
        Rev -> swarm_gossip:observe(Author,<<"kept:",Topic/binary>>,#{<<"kept">> => Kept,<<"revision">> => Rev})
    end.
%% Whether Author's current promise on Topic has lapsed.
lapsed(Author,Topic) ->
    case promise_revision(Author,Topic) of
        undefined -> false;
        Rev -> lapse_delay(Author,Topic,Rev)=:=0
    end.
-spec lapse_delay(binary(),binary(),integer()) -> non_neg_integer() | undefined.
lapse_delay(Author,Topic,Rev) -> lapse_wait(Rev,swarm_gossip_table:about(Author,<<"kept:",Topic/binary>>),utc()).
lapsed(Rev,Observations,Now) -> lapse_wait(Rev,Observations,Now)=:=0.
%% The newest observation for this revision decides, by time. A newer
%% "kept" cancels "not kept"; a different revision has its own observations.
lapse_wait(Rev,Observations,Now) ->
    %% Equal timestamps keep the last matching observation, as in the stable sort.
    Latest=lists:foldl(fun
        (#{revision := At,value := #{<<"revision">> := P,<<"kept">> := Kept}},Best)
                when P=:=Rev, Best=:=undefined orelse At>=element(1,Best) -> {At,Kept};
        (_,Best) -> Best
    end,undefined,Observations),
    case Latest of
        {At,false} -> max(0,At+?LAPSE_MS-Now);
        _ -> undefined
    end.
promise_revision(Author,Topic) ->
    try ets:lookup(swarm_gossip_table:table(),{Author,Author,Topic}) of
        [{_,#{revision := Rev}}] -> Rev;
        [] -> undefined
    catch error:badarg -> undefined end.

utc() -> erlang:system_time(millisecond).
