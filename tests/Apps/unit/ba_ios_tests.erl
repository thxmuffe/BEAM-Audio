-module(ba_ios_tests).
-include_lib("eunit/include/eunit.hrl").

%% A question with tool results is far longer than the iPhone socket's buffer.
long_request_test() ->
    {ok,Listen}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false}]),
    {ok,Port}=inet:port(Listen),
    {ok,App}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}]),
    {ok,Socket}=gen_tcp:accept(Listen),
    try
        ok=inet:setopts(Socket,[{packet,line}]),
        Long=binary:copy(<<"a">>,500000),
        spawn_link(fun() -> ok=gen_tcp:send(App,[Long,"\nnext\n"]) end),
        {ok,Line}=ba_ios:read_line(Socket,[]),
        ?assertEqual(<<Long/binary,"\n">>,iolist_to_binary(Line)),
        {ok,Next}=ba_ios:read_line(Socket,[]),
        ?assertEqual(<<"next\n">>,iolist_to_binary(Next))
    after
        [gen_tcp:close(S) || S <- [Socket,App,Listen]]
    end.
