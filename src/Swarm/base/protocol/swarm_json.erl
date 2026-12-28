%% Bounded JSON for signed documents and control messages: decode refuses
%% duplicate keys, deep nesting, long lists and long integers; exact/2 checks
%% that a map has exactly the expected keys.
-module(swarm_json).
-export([decode/1,exact/2,count/1,max_count/0,value/1]).
%% The largest integer every JSON reader keeps exact (2^53-1).
-define(MAX_COUNT,9007199254740991).
max_count() -> ?MAX_COUNT.
count(N) -> is_integer(N) andalso N>=0 andalso N=<?MAX_COUNT.
%% An atom as its name; true, false and everything else as they are.
value(V) when is_atom(V),V=/=true,V=/=false -> atom_to_binary(V);
value(V) -> V.
exact(M,Keys) -> true = is_map(M),true = lists:sort(maps:keys(M)) =:= lists:sort(Keys),ok.
decode(Data) when is_binary(Data),byte_size(Data) =< 32768 ->
    {V,_,<<>>} = json:decode(Data,{0,undefined},#{
        object_start => fun({D,_}) -> true = D < 5,{D+1,#{}} end,
        object_push => fun(K,X,{D,M}) -> false = maps:is_key(K,M),true = map_size(M) < 32,{D,M#{K => X}} end,
        object_finish => fun({_,M},Old) -> {M,Old} end,
        array_start => fun({D,_}) -> true = D < 5,{D+1,[]} end,
        array_push => fun(X,{D,L}) -> true = length(L) < 32,{D,[X|L]} end,
        array_finish => fun({_,L},Old) -> {lists:reverse(L),Old} end,
        integer => fun(B) -> true = byte_size(B) =< 16,binary_to_integer(B) end}),V.
