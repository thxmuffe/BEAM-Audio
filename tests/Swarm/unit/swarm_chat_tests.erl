-module(swarm_chat_tests).
-include_lib("eunit/include/eunit.hrl").
%% Users see joins, on-air starts and granted privileges other than on air;
%% presence, requests, on-air grants, removals, losses and off-air are debug
%% entries, kept apart and shown only with debug messages on.

texts(#{messages := M}) -> [{maps:get(sender,E),maps:get(text,E)} || E <- lists:reverse(M)].
debug_texts(#{debug := D}) -> [{maps:get(sender,E),maps:get(text,E)} || E <- lists:reverse(D)].
step(Message,S) -> {noreply,Next}=swarm_chat:handle_info(Message,S),Next.

visible_notices_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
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

%% A long line goes in parts of at most 800 bytes, never cut inside a character.
parts_test() ->
    Text=binary:copy(<<"ä"/utf8>>,500),
    Parts=swarm_chat:parts(Text,800),
    ?assertEqual(2,length(Parts)),
    ?assert(lists:all(fun(P) -> byte_size(P)=<800 andalso is_binary(unicode:characters_to_binary(P)) end,Parts)),
    ?assertEqual(Text,iolist_to_binary(Parts)),
    ?assertEqual([<<"short">>],swarm_chat:parts(<<"short">>,800)).

%% Parts arrive in any order; the line is shown once, whole, when all are in.
%% A debug line goes to the debug entries; a part that disagrees is dropped.
long_and_debug_lines_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    try
        Id=binary:copy(<<"C">>,32),
        S0=#{messages => [],debug => [],present => [],privileges => undefined},
        S1=step({chat_part,<<"A">>,Id,2,2,<<"world">>,message,1},S0),
        ?assertEqual([],texts(S1)),
        S2=step({chat_part,<<"A">>,Id,2,3,<<"other">>,message,1},S1),
        S3=step({chat_part,<<"A">>,Id,1,2,<<"hello ">>,message,1},S2),
        ?assertEqual([{<<"A">>,<<"hello world">>}],texts(S3)),
        ?assertEqual(#{},maps:get(parts,S3)),
        S4=step({chat_part,<<"A">>,Id,1,2,<<"hello ">>,message,1},S3),
        ?assertEqual(#{Id => [1]},maps:map(fun(_,#{texts := T}) -> maps:keys(T) end,
            maps:from_list([{I,V} || {{_,I},V} <- maps:to_list(maps:get(parts,S4))]))),
        S5=step({chat_line,<<"A">>,binary:copy(<<"D">>,32),<<"AI · claude: hi">>,debug,2},S3),
        ?assertEqual([{<<"A">>,<<"hello world">>}],texts(S5)),
        ?assertEqual([{<<"A">>,<<"AI · claude: hi">>}],debug_texts(S5))
    after unlink(Graph),exit(Graph,shutdown) end.

%% The gossip process only hands a chat record over; this process reads it.
%% A replay brings lines again, and in any order: none is shown twice.
gossip_records_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    try
        Id=fun(C) -> binary:copy(<<C>>,32) end,
        R=fun(Topic,V,Rev) -> {gossip,#{author => <<"A">>,subject => <<"S">>,topic => Topic,value => V,revision => Rev}} end,
        Records=[R(<<"chat:",(Id($A))/binary>>,#{<<"text">> => <<"hi">>},1000),
                 R(<<"chat:",(Id($B))/binary,":2">>,#{<<"text">> => <<"world">>,<<"of">> => 2},2000),
                 R(<<"chat:",(Id($B))/binary,":1">>,#{<<"text">> => <<"hello ">>,<<"of">> => 2},2000),
                 R(<<"chat:",(Id($C))/binary>>,#{<<"text">> => <<"quiet">>,<<"level">> => <<"debug">>},3000)],
        S0=#{messages => [],debug => [],present => [],privileges => undefined},
        Shown=[{<<"A">>,<<"hello world">>},{<<"A">>,<<"hi">>}],
        [begin
            S=lists:foldl(fun step/2,S0,Order),
            ?assertEqual(Shown,lists:sort(texts(S))),
            ?assertEqual([{<<"A">>,<<"quiet">>}],debug_texts(S))
         end || Order <- [Records,lists:reverse(Records),Records++Records]],
        #{messages := M}=lists:foldl(fun step/2,S0,Records),
        ?assertEqual([2,1],[maps:get(time,E) || E <- M])
    after unlink(Graph),exit(Graph,shutdown) end.

%% Errors stay in the ordinary list, marked: a notice, and a crash summary from any Device.
errors_are_marked_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    try
        S0=#{messages => [],debug => [],present => [],privileges => undefined},
        _=swarm_published_state:open(swarm_chat_state),
        {noreply,S1}=swarm_chat:handle_cast({notice,calibration,<<"A">>,<<"failed">>,error},S0),
        S2=step({chat_line,<<"B">>,binary:copy(<<"D">>,32),<<"System: ba_x stopped (badmatch).">>,message,1},S1),
        ?assertMatch([#{level := error,sender := <<"B">>},#{level := error,topic := calibration,sender := <<"A">>}],maps:get(messages,S2))
    after unlink(Graph),exit(Graph,shutdown) end.

%% A plain message or an unrecognized command reaches the chat owner unchanged.
local_text_test() ->
    true=register(swarm_chat,self()),
    try
        lists:foreach(fun(Text) ->
            {Pid,Ref}=spawn_monitor(fun() -> ok=swarm_chat_command:submit(Text) end),
            receive
                {'$gen_call',From,{send,Text,message}} -> gen_server:reply(From,ok)
            after 1000 -> error(no_chat_message) end,
            receive {'DOWN',Ref,process,Pid,normal} -> ok after 1000 -> error(no_reply) end
        end,[<<" plain text  ">>,<<" /unknown command  ">>])
    after unregister(swarm_chat) end.
