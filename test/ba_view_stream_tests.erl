-module(ba_view_stream_tests).
-include_lib("eunit/include/eunit.hrl").

%% Chat reaches the page as additions: the first look sends what is there,
%% later looks only new lines and the ids of lines that left the history.
chat_goes_to_the_page_as_additions_test() ->
    Self=self(),Send=fun(E) -> Self ! E end,
    M=fun(Id) -> #{<<"id">> => Id,<<"sender">> => <<"S">>,<<"time">> => 1,<<"text">> => Id} end,
    S1=ba_view_stream:chat(Send,<<"tab">>,[M(<<"a">>),M(<<"b">>)],#{}),
    ?assertMatch(#{<<"type">> := <<"chat">>,<<"add">> := [#{<<"id">> := <<"a">>},#{<<"id">> := <<"b">>}],<<"remove">> := []},event()),
    ?assertEqual(S1,ba_view_stream:chat(Send,<<"tab">>,[M(<<"a">>),M(<<"b">>)],S1)),
    ?assertEqual(none,event()),
    _=ba_view_stream:chat(Send,<<"tab">>,[M(<<"b">>),M(<<"c">>)],S1),
    ?assertMatch(#{<<"add">> := [#{<<"id">> := <<"c">>}],<<"remove">> := [<<"a">>]},event()).
event() -> receive {event,Body} -> json:decode(Body) after 0 -> none end.
