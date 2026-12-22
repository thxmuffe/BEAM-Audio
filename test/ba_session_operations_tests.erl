-module(ba_session_operations_tests).
-include_lib("eunit/include/eunit.hrl").

rename_test() ->
    S=#{state => authorized,held => [],session => <<"X">>,name => <<"Previous">>,settings => #{}},
    ?assertEqual(<<"Previous">>,ba_session_operations:name(S)),
    ?assertEqual({{error,forbidden},S},ba_session_operations:rename(<<"New">>,S)),
    ?assertEqual({{error,invalid_session_name},S},ba_session_operations:rename(<<255>>,S)),
    ?assertNot(ba_session_operations:valid_name(binary:copy(<<"x">>,129))),
    Next=ba_session_records:write(<<"session_name">>,#{<<"name">> => <<"New">>},S),
    ?assertEqual(<<"New">>,ba_session_operations:name(Next)).
