-module(ba_update_notice_tests).
-include_lib("eunit/include/eunit.hrl").

news_test() ->
    ?assertEqual(running,ba_update_notice:news("0.2 (b) today","0.2 (b) today")),
    ?assertEqual(updated,ba_update_notice:news("0.2 (b) today","0.1 (a) before")),
    ?assertEqual(updated,ba_update_notice:news("0.2 (b) today",none)).
