-module(swarm_session_operations_tests).
-include_lib("eunit/include/eunit.hrl").

rename_test() ->
    S=#{state => authorized,held => [],session => <<"X">>,name => <<"Previous">>,settings => #{}},
    ?assertEqual(<<"Previous">>,swarm_session_operations:name(S)),
    ?assertEqual({{error,forbidden},S},swarm_session_operations:rename(<<"New">>,S)),
    ?assertEqual({{error,invalid_session_name},S},swarm_session_operations:rename(<<255>>,S)),
    ?assertNot(swarm_session_operations:valid_name(binary:copy(<<"x">>,129))),
    Next=swarm_session_records:write(<<"session_name">>,#{<<"name">> => <<"New">>},S),
    ?assertEqual(<<"New">>,swarm_session_operations:name(Next)).

%% The link's placeholder is not a name to remember; the last known name is.
known_name_test() ->
    S=#{session => <<"X">>,settings => #{}},
    ?assertEqual(undefined,swarm_session_operations:known_name(S#{name => <<"Session">>})),
    ?assertEqual(<<"PCS">>,swarm_session_operations:known_name(S#{name => <<"PCS">>})).
