-module(ba_update_notice_tests).
-include_lib("eunit/include/eunit.hrl").

news_test() ->
    ?assertEqual(nothing,ba_update_notice:news("0.2 (b) today","0.2 (b) today")),
    ?assertEqual({announce,"0.2 (b) today"},ba_update_notice:news("0.2 (b) today","0.1 (a) before")),
    ?assertEqual({announce,"0.2 (b) today"},ba_update_notice:news("0.2 (b) today",none)),
    ?assertEqual(nothing,ba_update_notice:news("development",none)).
