%% What the listeners below a neighbour say about their delay, in one value
%% that does not grow with their number. A listener's batch is a summary of one;
%% merging summaries gives the summary of all of them. Pure; the Device that
%% receives them (ba_response_time) keeps and forwards them. Times are
%% Session UTC in ms; delays are in ns, as the batches are.
-module(swarm_fold).
-export([batch/3,merge/1,up/1,slack/1,fresh/2,window/0,to_wire/1,from_wire/1]).

batch(Count,Sum,At) when Count>0,Sum>=0 ->
    #{listeners => 1,slowest => round(Sum/Count),oldest => At,newest => At,count => Count,sum => round(Sum),depth => 0}.

merge([Summary|Rest]) -> lists:foldl(fun merge/2,Summary,Rest).
merge(#{listeners := N1,slowest := S1,oldest := O1,newest := W1,count := C1,sum := M1,depth := D1},
      #{listeners := N2,slowest := S2,oldest := O2,newest := W2,count := C2,sum := M2,depth := D2}) ->
    #{listeners => N1+N2,slowest => max(S1,S2),oldest => min(O1,O2),newest => max(W1,W2),count => C1+C2,sum => M1+M2,
      depth => max(D1,D2)}.

%% One more hop from the listeners it summarizes.
up(#{depth := Depth}=Summary) -> Summary#{depth := Depth+1}.

%% A Device sends up once a second, so a summary may be a second late for each hop it travelled.
slack(#{depth := Depth}) -> Depth*1000.

%% How recent a delay report must be to count, and whether a summary is (with its lateness allowed).
window() -> 12000.
fresh(Now,#{newest := Newest}=Summary) -> Newest+slack(Summary)>=Now-window().

to_wire(#{listeners := N,slowest := S,oldest := O,newest := W,count := C,sum := M,depth := D}) ->
    #{<<"listeners">> => N,<<"slowest">> => S,<<"oldest">> => O,<<"newest">> => W,<<"count">> => C,<<"sum">> => M,
      <<"depth">> => D}.

%% Only whole, non-negative numbers, and nothing else, are a summary.
from_wire(#{<<"listeners">> := N,<<"slowest">> := S,<<"oldest">> := O,<<"newest">> := W,<<"count">> := C,<<"sum">> := M,
            <<"depth">> := D}=Wire)
        when map_size(Wire)=:=7,is_integer(N),N>0,is_integer(S),S>=0,is_integer(O),O>=0,is_integer(W),W>=O,
             is_integer(C),C>0,is_integer(M),M>=0,is_integer(D),D>=0,D=<255 ->
    #{listeners => N,slowest => S,oldest => O,newest => W,count => C,sum => M,depth => D}.
