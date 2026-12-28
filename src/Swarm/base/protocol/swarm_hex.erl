%% Identifiers on the wire are upper-case hex of an exact length
%% (binary:encode_hex/1 output): 32 for random IDs, 64 for Device keys.
-module(swarm_hex).
-export([valid/2,random/1]).

valid(B,N) when is_binary(B),byte_size(B) =:= N ->
    re:run(B,<<"^[0-9A-F]+$">>,[{capture,none}]) =:= match;
valid(_,_) -> false.

%% A new identifier of Bytes random bytes, twice as many characters.
random(Bytes) -> binary:encode_hex(crypto:strong_rand_bytes(Bytes)).
