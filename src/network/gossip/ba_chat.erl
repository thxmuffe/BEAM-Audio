%% Bounded text history for this Session: chat lines, each a signed gossip
%% record (`chat:<id>`, an hour long, so a Device that joins later sees the
%% last hour), plus
%% local info entries this Device derives from authenticated links and signed
%% privilege changes. Info entries are never sent; every Device derives its own.
%% Debug entries (presence, requests, by-design stops) are kept apart, bounded,
%% and shown only when the person turns on debug messages in chat.
-module(ba_chat).
-behaviour(gen_server).
-export([start_link/0,send/1,history/0,notice/4]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
send(Text) -> gen_server:call(ba_session_scope:ref(?MODULE),{send,Text}).
history() ->
    case ba_published_state:read(ba_chat_state) of
        {ok,#{value := Messages}} -> Messages;
        unknown -> []
    end.
notice(Topic,Subject,Text,Level) when Level=:=info;Level=:=debug ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{notice,Topic,Subject,Text,Level}).
init([]) ->
    process_flag(trap_exit,true),
    _=ba_published_state:open(ba_chat_state),
    %% One shared handler dispatches notices to the reporting Session.

    logger:add_handler(ba_chat,ba_crash_notices,#{level => error,config => #{recipient => self()}}),
    %% Membership starts first; ask for its current view so the baseline is the
    %% Session as this Device first saw it and every later member is a join.
    self() ! resync,
    {ok,#{messages => [],debug => [],present => [],privileges => undefined}}.
handle_call(Request,From,S) ->
    {reply,_,Next}=Result=on_call(Request,From,S),publish_history(S,Next),Result.
handle_cast(Message,S) ->
    {noreply,Next}=Result=on_cast(Message,S),publish_history(S,Next),Result.
handle_info(Message,S) ->
    {noreply,Next}=Result=on_info(Message,S),publish_history(S,Next),Result.
publish_history(#{messages := M,debug := D},#{messages := M,debug := D}) -> ok;
publish_history(_,#{messages := M,debug := D}) ->
    ba_published_state:publish(ba_chat_state,lists:reverse(M)++lists:reverse(D)).

%% A line fits one datagram as a gossip record (ba_gossip: 800 bytes).
on_call({send,Text},_,S) when is_binary(Text),byte_size(Text)>0,byte_size(Text)=<800 ->
    {Reply,M}=publish(Text,maps:get(messages,S)),{reply,Reply,S#{messages := M}};
on_call(_,_,S) -> {reply,{error,invalid_text},S}.
on_cast({notice,Topic,Subject,Text,info},S) ->
    {noreply,info(Subject,Text,#{topic => Topic},S)};
on_cast({notice,Topic,Subject,Text,debug},S) ->
    {noreply,debug(Subject,Text,#{topic => Topic},S)};
on_cast(_,S) -> {noreply,S}.
on_info(resync,S) ->
    case ba_session_scope:whereis(ba_session) of undefined -> ok;_ -> ba_session:resend_chat() end,
    {noreply,S};
on_info({ba_crash_notice,Text},S) ->
    %% This worker may wait on the ordinary chat API; the failing process never
    %% does. Lost membership/transport simply drops this one attempt.
    M=try publish(Text,maps:get(messages,S)) of {_,Messages} -> Messages catch _:_ -> maps:get(messages,S) end,
    {noreply,S#{messages := M}};
%% A worker stopped itself for a reason of its own: by design, so debug only.
on_info({ba_debug_notice,Text},S) ->
    {Pub,_}=ba_authentication:identity(),
    {noreply,debug(binary:encode_hex(Pub),Text,S)};
%% Another Device's line, from gossip; lines from Devices this one excluded are not shown.
on_info({chat_line,Author,Id,Text,At},S) ->
    case ba_device_state:blocked(Author) of
        true -> {noreply,S};
        false -> {noreply,S#{messages := add(Id,Author,Text,At,maps:get(messages,S))}}
    end;
%% Presence follows links, which drop and return with networks and restarts.
%% Users see joins (signed membership, below), not reconnects: debug only.
on_info({participants,Ids},#{present := Present}=S) ->
    {noreply,lists:foldl(fun(Peer,Acc) -> debug(Peer,<<"is online">>,Acc) end,S#{present := Ids},Ids--Present)};
%% Privileges affect everyone, so each signed change is shown to everyone.
%% A request waits for an answer from a Device that can give rights.
on_info({privilege_requested,Device,Wire},S) ->
    Text=case [T || {Privilege,T} <- [{on_air,<<"asks to go on air">>},{grant,<<"asks for the right to give and take rights">>},
                                      {ban,<<"asks for the right to ban Devices">>}],ba_privileges:wire(Privilege)=:=Wire] of
        [T] -> T;[] -> <<"asks for a right">> end,
    {noreply,debug(Device,Text,S)};
%% A Device starts or stops sending sound to the Session (seen locally).
on_info({on_air,Device,true},S) -> {noreply,info(Device,<<"is going on air">>,S)};
on_info({on_air,Device,false},S) -> {noreply,debug(Device,<<"went off air">>,S)};
on_info({session_privileges,New},#{privileges := undefined}=S) -> {noreply,S#{privileges := New}};
%% Shown to users: a Device joining (new signed member) and privileges gained.
%% Losses and removals are debug-level, like presence.
on_info({session_privileges,New},#{privileges := Old}=S) ->
    Joined=[{info,Id,<<"joined the Session">>} || Id <- lists:sort(maps:keys(New)),not maps:is_key(Id,Old)],
    Changes=[{Level,Id,Text} || Id <- lists:sort(maps:keys(New)),maps:is_key(Id,Old),{Privilege,Gained,Lost,GainLevel} <- named(),
        {Had,Has} <- [{ba_privileges:has(Privilege,maps:get(Id,Old)),ba_privileges:has(Privilege,maps:get(Id,New))}],
        Had=/=Has,{Level,Text} <- [case Has of true -> {GainLevel,Gained};false -> {debug,Lost} end]]
        ++[{debug,Id,<<"was removed from the Session">>} || Id <- lists:sort(maps:keys(Old)),not maps:is_key(Id,New)],
    {noreply,lists:foldl(fun({info,Id,Text},Acc) -> info(Id,Text,Acc);({debug,Id,Text},Acc) -> debug(Id,Text,Acc) end,
        S#{privileges := New},Joined++Changes)};
on_info(_,S) -> {noreply,S}.
named() ->
    [{on_air,<<"can now go on air">>,<<"can no longer go on air">>,debug},
     {grant,<<"can now give and take privileges">>,<<"can no longer give and take privileges">>,info},
     {ban,<<"can now ban Devices">>,<<"can no longer ban Devices">>,info}].
%% The text completes a sentence that starts with the subject Device's name.
info(Subject,Text,S) -> info(Subject,Text,#{},S).
info(Subject,Text,Fields,#{messages := M}=S) ->
    Entry=#{id => binary:encode_hex(crypto:strong_rand_bytes(16)),sender => Subject,text => Text,
            time => erlang:system_time(second),level => info},
    S#{messages := lists:sublist([maps:merge(Fields,Entry)|M],200)}.
%% Shown only with debug messages on; also OTP Logger at debug level.
debug(Subject,Text,S) -> debug(Subject,Text,#{},S).
debug(Subject,Text,Fields,#{debug := D}=S) ->
    logger:debug(#{event => session_notice,device => Subject,text => Text}),
    Entry=#{id => binary:encode_hex(crypto:strong_rand_bytes(16)),sender => Subject,text => Text,
            time => erlang:system_time(second),level => debug},
    S#{debug := lists:sublist([maps:merge(Fields,Entry)|D],100)}.
terminate(_,_) ->
    Other=[P || P <- ba_session_scope:all(ba_chat),P=/=self()],
    Default=erlang:whereis(ba_chat),
    case Other=:=[] andalso (Default=:=undefined orelse Default=:=self()) of
        true -> logger:remove_handler(ba_chat);false -> ok end,ok.

publish(Text,S) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    {Pub,_}=ba_authentication:identity(),Self=binary:encode_hex(Pub),
    case ba_session:published_status() of
        #{state := authorized} ->
            ba_gossip:observe(session,<<"chat:",Id/binary>>,#{<<"text">> => Text}),
            {ok,add(Id,Self,Text,erlang:system_time(second),S)};
        _ -> {{error,no_authorized_membership},S}
    end.
add(Id,Peer,Text,At,S) ->
    case lists:any(fun(M) -> maps:get(id,M)=:=Id andalso maps:get(sender,M)=:=Peer end,S) of
        true -> S;
        false -> lists:sublist([#{id => Id,sender => Peer,text => Text,time => At}|S],200)
    end.
