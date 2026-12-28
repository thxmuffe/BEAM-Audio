-module(swarm_json_tests).
-include_lib("eunit/include/eunit.hrl").

count_is_a_whole_number_every_reader_keeps_exact_test() ->
    Max=swarm_json:max_count(),
    ?assertEqual([true,true,false,false,false,false],[swarm_json:count(N) || N <- [0,Max,Max+1,-1,1.0,<<"1">>]]).

only_names_become_text_test() ->
    ?assertEqual([<<"ready">>,<<"undefined">>,true,false,3,<<"x">>],[swarm_json:value(V) || V <- [ready,undefined,true,false,3,<<"x">>]]).

random_identifiers_are_valid_and_new_test() ->
    Id=swarm_hex:random(16),
    ?assert(swarm_hex:valid(Id,32)),
    ?assertNotEqual(Id,swarm_hex:random(16)).
