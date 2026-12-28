%% The Trickle algorithm (RFC 6206): when to send gossip. A pure value; its
%% owner keeps it, sets one timer for due/1 and calls fire/2 when it is due.
%%
%% Each interval of length I has one send point, chosen at random in its
%% second half. At that point the owner sends, unless it already heard k
%% consistent messages (the same digest) in this interval: then that send is
%% redundant and skipped. When an interval ends, the next is twice as long,
%% up to Imax. Anything inconsistent (a different digest, a change of one's
%% own records) restarts from Imin, so news spreads fast and quiet state costs
%% about k messages per interval among neighbours.
%%
%% Times are in milliseconds on any monotonic clock the owner chooses.
-module(swarm_trickle).
-export([new/4,heard/1,reset/2,due/1,fire/2]).

%% Imin and Imax are interval lengths, Imin =< Imax; K is the redundancy constant.
new(Imin,Imax,K,Now) when is_integer(Imin),Imin>=2,is_integer(Imax),Imax>=Imin,is_integer(K),K>=1 ->
    interval(#{imin => Imin,imax => Imax,k => K,i => Imin},Now).

%% A consistent message was heard (RFC 6206 4.2 step 3).
heard(#{c := C}=T) -> T#{c := C+1}.

%% Something inconsistent was heard or happened (step 6): start again from
%% Imin, unless the current interval already is Imin.
reset(#{i := I,imin := Imin}=T,Now) when I>Imin -> interval(T#{i := Imin},Now);
reset(T,_) -> T.

%% When fire/2 next has something to do.
due(#{sent := false,at := At}) -> At;
due(#{start := Start,i := I}) -> Start+I.

%% {send | quiet, T}: send means transmit now (step 4). An ended interval is
%% followed by one twice as long (step 5); after a long wait it starts now, so
%% missed intervals send nothing.
fire(#{sent := false,at := At,c := C,k := K}=T,Now) when Now>=At ->
    {case C<K of true -> send;false -> quiet end,T#{sent := true}};
fire(#{start := Start,i := I,imax := Imax}=T,Now) when Now>=Start+I ->
    fire(interval(T#{i := min(2*I,Imax)},max(Start+I,Now)),Now);
fire(T,_) -> {quiet,T}.

interval(#{i := I}=T,Start) ->
    Half=I div 2,
    T#{start => Start,at => Start+Half+rand:uniform(I-Half)-1,c => 0,sent => false}.
