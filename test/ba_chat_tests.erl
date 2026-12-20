-module(ba_chat_tests).
-include_lib("eunit/include/eunit.hrl").
%% Users see joins, on-air starts and granted privileges other than on air;
%% presence, requests, on-air grants, removals, losses and off-air are debug
%% entries, kept apart and shown only with debug messages on.

texts(#{messages := M}) -> [{maps:get(sender,E),maps:get(text,E)} || E <- lists:reverse(M)].
debug_texts(#{debug := D}) -> [{maps:get(sender,E),maps:get(text,E)} || E <- lists:reverse(D)].
step(Message,S) -> {noreply,Next}=ba_chat:handle_info(Message,S),Next.

local_commands_test() ->
    ?assertEqual(calibrate,ba_chat_command:decode(<<"/calibrate">>)),
    ?assertEqual(calibrate,ba_chat_command:decode(<<" /calbirate\n">>)),
    [?assertEqual(ai,ba_chat_command:decode(Line)) ||
        Line <- [<<"/ai">>,<<" /AI login">>,<<"/ai\tprivate">>,<<"/ai\nprivate">>]],
    ?assertMatch({error,_},ba_chat_command:submit(<<"/ai login">>)),
    lists:foreach(fun(Text) -> ?assertEqual({message,Text},ba_chat_command:decode(Text)) end,
                  [<<" /unknown ">>,<<"/calibrate all">>,<<"Try /calibrate">>,<<"/air">>]).

visible_notices_test() ->
    {ok,Graph}=ba_local_graph:start_link(),
    try visible_notices()
    after unlink(Graph),exit(Graph,shutdown) end.
visible_notices() ->
    S0=#{messages => [],debug => [],present => [],privileges => undefined},
    S1=step({session_privileges,#{<<"A">> => [<<"grant">>]}},S0),
    S2=step({participants,[<<"A">>,<<"I">>]},S1),
    S3=step({session_privileges,#{<<"A">> => [<<"grant">>],<<"I">> => []}},S2),
    S4=step({participants,[<<"A">>]},S3),
    S5=step({participants,[<<"A">>,<<"I">>]},S4),
    S6=step({session_privileges,#{<<"A">> => [<<"grant">>],<<"I">> => [<<"on_air">>]}},S5),
    S7=step({on_air,<<"I">>,true},S6),
    S8=step({on_air,<<"I">>,false},S7),
    S9=step({session_privileges,#{<<"A">> => [<<"grant">>],<<"I">> => []}},S8),
    S10=step({session_privileges,#{<<"A">> => [<<"grant">>]}},S9),
    ?assertEqual([{<<"I">>,<<"joined the Session">>},{<<"I">>,<<"is going on air">>}],texts(S10)),
    ?assert(lists:all(fun(E) -> maps:get(level,E)=:=info end,maps:get(messages,S10))),
    ?assert(lists:member({<<"I">>,<<"can now go on air">>},debug_texts(S10))),
    ?assertNot(lists:member({<<"I">>,<<"is online">>},debug_texts(S10))),
    ?assert(lists:all(fun(E) -> maps:get(level,E)=:=debug end,maps:get(debug,S10))).
