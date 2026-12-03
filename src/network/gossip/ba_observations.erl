%% Observations of one subject and topic from many authors, combined so that
%% newer ones weigh more. A pure value; its owner keeps it.
%%
%% Each author counts once: its newest revision replaces older ones, however
%% many routes they arrive by. An observation is {Count, Sum} (a batch of
%% measurements); a single number X is {1, X} and a yes/no answer is {1, 1}
%% or {1, 0}, so the mean of answers is the share of yes. At most Limit
%% authors are kept, the most recently observed.
%%
%% aggregate/3 weighs each observation by 2^(-age / HalfLife) (exponential
%% decay): an observation one half-life old counts half. Two half-lives, one
%% short and one long, show a trend: more weight under the short one means
%% observations are increasing now.
%%
%% Times are in milliseconds on any clock the authors share (Session UTC).
-module(ba_observations).
-export([new/1,put/5,aggregate/3,prune/4,authors/1,slowest/2]).

new(infinity) -> #{limit => infinity,entries => #{}};
new(Limit) when is_integer(Limit),Limit>0 -> #{limit => Limit,entries => #{}}.

put(Author,Value,Revision,At,#{limit := Limit,entries := Entries}=O) ->
    {Count,Sum}=value(Value),
    case maps:find(Author,Entries) of
        {ok,#{revision := Old}} when Old>=Revision -> O;
        _ -> O#{entries := newest(Limit,Entries#{Author => #{count => Count,sum => Sum,revision => Revision,at => At}})}
    end.

%% #{weight, count, sum, mean, authors}: weight sums each author's decay
%% factor, count and sum add each batch scaled by it; mean is undefined
%% without weight.
aggregate(#{entries := Entries},HalfLife,Now) when HalfLife>0 ->
    {W,C,S}=maps:fold(fun(_,#{count := N,sum := X,at := At},{W0,C0,S0}) ->
        F=math:pow(2,-max(0,Now-At)/HalfLife),
        {W0+F,C0+F*N,S0+F*X}
    end,{0.0,0.0,0.0},Entries),
    #{weight => W,count => C,sum => S,mean => case C>0 of true -> S/C;false -> undefined end,
      authors => map_size(Entries)}.

%% Forgets observations whose weight fell below Floor (of 1).
prune(#{entries := Entries}=O,HalfLife,Now,Floor) ->
    O#{entries := maps:filter(fun(_,#{at := At}) -> math:pow(2,-max(0,Now-At)/HalfLife)>=Floor end,Entries)}.

authors(#{entries := Entries}) -> maps:keys(Entries).

%% Highest fresh batch mean and the time of the latest fresh report.
slowest(#{entries := Entries},Since) ->
    maps:fold(fun
        (_,#{at := At},Acc) when At<Since -> Acc;
        (_,#{count := N,sum := Sum,at := At},undefined) -> {Sum/N,At};
        (_,#{count := N,sum := Sum,at := At},{Mean,Latest}) -> {max(Mean,Sum/N),max(Latest,At)}
    end,undefined,Entries).

value({Count,Sum}) when is_number(Count),Count>0,is_number(Sum) -> {Count,Sum};
value(true) -> {1,1};
value(false) -> {1,0};
value(X) when is_number(X) -> {1,X}.

newest(infinity,Entries) -> Entries;
newest(Limit,Entries) when map_size(Entries)=<Limit -> Entries;
newest(Limit,Entries) ->
    Sorted=lists:sort(fun({_,A},{_,B}) -> maps:get(at,A)>=maps:get(at,B) end,maps:to_list(Entries)),
    maps:from_list(lists:sublist(Sorted,Limit)).
