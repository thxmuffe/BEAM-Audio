-module(ba_ios_tests).
-include_lib("eunit/include/eunit.hrl").

%% A bridge request can exceed the socket buffer.
long_request_test() ->
    {ok,Listen}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false}]),{ok,Port}=inet:port(Listen),
    {ok,App}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}]),
    {ok,S}=gen_tcp:accept(Listen),ok=inet:setopts(S,[{packet,line}]),
    Long=binary:copy(<<"a">>,500000),
    spawn_link(fun() -> ok=gen_tcp:send(App,[Long,"\nnext\n"]) end),
    {ok,Line}=ba_ios:read_line(S,[]),?assertEqual(<<Long/binary,"\n">>,iolist_to_binary(Line)),
    {ok,Next}=ba_ios:read_line(S,[]),?assertEqual(<<"next\n">>,iolist_to_binary(Next)),
    [gen_tcp:close(X) || X <- [S,App,Listen]].
