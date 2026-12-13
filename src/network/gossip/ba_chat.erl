%% Bounded text history for this Session: chat lines, each a signed gossip
%% record (`chat:<id>`, an hour long, so a Device that joins later sees the
%% last hour), plus
%% local info entries this Device derives from authenticated links and signed
%% privilege changes. Info entries are never sent; every Device derives its own.
%% Debug entries (presence, requests, by-design stops) are kept apart, bounded,
%% and shown only when the person turns on debug messages in chat.
-module(ba_chat).
-behaviour(gen_server).
-export([start_link/0,send/1,history/0,notice/4,trace/1,incident/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-define(TRACE_INTERVAL_MS,15000).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
send(Text) -> gen_server:call(ba_session_scope:ref(?MODULE),{send,Text}).
history() ->
    case ba_published_state:read(ba_chat_state) of
        {ok,#{value := Messages}} -> Messages;
        unknown -> []
    end.
notice(Topic,Subject,Text,Level) when Level=:=info;Level=:=debug ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{notice,Topic,Subject,Text,Level}).
%% Debug is opt-in. Quiet reports travel one hop, incident reports go to chat.
debug_on() -> ba_settings:get(debug,false)=:=true.
%% An audio incident (ba_audio_trace:emit/2): a measurement and a chat trace.
incident(Reason,Fields) ->
    ba_measurements:record(<<"audio.incident">>,Fields#{reason => Reason}),
    trace(Fields#{reason => Reason,confidence => maps:get(confidence,Fields,<<"observed">>),
        session_us => maps:get(session_us,Fields,erlang:system_time(microsecond))}).
trace(Fields) ->
    case debug_on() andalso ba_session_scope:whereis(?MODULE) of
        P when is_pid(P) -> gen_server:cast(P,{trace,Fields});
        _ -> ok
    end.
init([]) ->
    process_flag(trap_exit,true),
    _=ba_published_state:open(ba_chat_state),
    %% One shared handler dispatches notices to the reporting Session.

    logger:add_handler(ba_chat,ba_crash_notices,#{level => error,config => #{recipient => self()}}),
    %% Membership starts first; ask for its current view so the baseline is the
    %% Session as this Device first saw it and every later member is a join.
    self() ! resync,
    {ok,trace_timer(#{messages => [],debug => [],present => [],privileges => undefined,
                      trace_at_ms => erlang:monotonic_time(millisecond)})}.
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
on_cast({trace,Fields},S) ->
    W=ba_audio_trace:wire(Fields),Reason=maps:get(<<"reason">>,W),
    Identity=case Reason of
        <<"runtime_notice">> -> maps:get(<<"description">>,W,<<>>);
        <<"engine_command_failed">> -> maps:get(<<"description">>,W,<<>>);
        <<"media_path_state">> -> maps:get(<<"value">>,W,0);
        _ -> undefined
    end,
    Key={maps:get(<<"stage">>,W),maps:get(<<"ssrc">>,W,0),Reason,Identity},
    Pending=maps:get(trace_pending,S,#{}),
    case maps:find(Key,Pending) of
        {ok,Old} ->
            Combined=W#{<<"count">> := maps:get(<<"count">>,Old)+maps:get(<<"count">>,W),
                <<"first_us">> => maps:get(<<"first_us">>,Old,maps:get(<<"session_us">>,Old))},
            {noreply,trace_timer(S#{trace_pending => Pending#{Key => Combined}})};
        error when map_size(Pending)<128 -> {noreply,trace_timer(S#{trace_pending => Pending#{Key => W}})};
        error -> {noreply,S#{trace_overflow => maps:get(trace_overflow,S,0)+1}}
    end;
on_cast(_,S) -> {noreply,S}.
on_info(flush_trace,S) ->
    case debug_on() of
        true -> on_info(send_report,S);
        false ->  %% turned off: drop anything pending and report nothing
            {noreply,trace_timer(maps:remove(trace_timer,maps:remove(trace_signature,S#{trace_pending => #{},trace_overflow => 0,
                trace_at_ms => erlang:monotonic_time(millisecond)})))}
    end;
on_info(send_report,S0) ->
    S=maps:remove(trace_timer,S0),
    Audio=case ba_published_state:read(ba_audio_handler_state) of
        {ok,#{value := #{audio := Rows}}} -> Rows;
        _ -> #{}
    end,
    Feed=case ba_published_state:read(ba_audio_connection_stats) of
        {ok,#{value := #{audio := #{measure := M}}}} -> #{measure => M};
        _ -> #{}
    end,
    Now=erlang:monotonic_time(millisecond),
    Events=maps:values(maps:get(trace_pending,S,#{})),Overflow=maps:get(trace_overflow,S,0),
    Both=maps:merge(Audio,Feed),Signature=ba_audio_trace:signature(Both),
    %% A quiet interval (nothing happened, nothing changed) is not worth a record
    %% flooded to every Device; the first report after debug is on always goes.
    Quiet=Events=:=[] andalso Overflow=:=0 andalso maps:get(trace_signature,S,undefined)=:=Signature,
    Next=case Quiet of
        true -> S;
        false ->
            W=ba_audio_trace:summary(Now-maps:get(trace_at_ms,S,Now-?TRACE_INTERVAL_MS),Events,Both,Overflow),
            (publish_trace(W,S))#{trace_signature => Signature}
    end,
    {noreply,trace_timer(Next#{trace_pending => #{},trace_overflow => 0,trace_at_ms => Now})};
on_info({trace_line,Author,Id,Text,At,W},S) ->
    case ba_device_state:blocked(Author) of
        true -> {noreply,S};
        false -> {noreply,add_trace(Id,Author,Text,At,W,S)}
    end;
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
    Description=unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(Text),min(100,byte_size(Text)))),
    on_cast({trace,#{reason => <<"runtime_notice">>,stage => <<"runtime">>,description => Description}},S);
%% Another Device's line, from gossip; lines from Devices this one excluded are not shown.
on_info({chat_line,Author,Id,Text,At},S) ->
    case ba_device_state:blocked(Author) of
        true -> {noreply,S};
        false -> {noreply,S#{messages := add(Id,Author,Text,At,maps:get(messages,S))}}
    end;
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

%% Trace entries retain the existing debug display level; trace_level and the
%% structured fields distinguish them without adding UI settings or controls.
trace_timer(#{trace_timer := _}=S) -> S;
trace_timer(S) ->
    Timer=erlang:send_after(?TRACE_INTERVAL_MS,self(),flush_trace),
    S#{trace_timer => Timer,trace_at_ms => maps:get(trace_at_ms,S,erlang:monotonic_time(millisecond))}.
publish_trace(W,S) ->
    Text=ba_audio_trace:text(W),Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    {Pub,_}=ba_authentication:identity(),Author=binary:encode_hex(Pub),
    Quiet=map_size(maps:get(trace_pending,S,#{}))=:=0 andalso maps:get(trace_overflow,S,0)=:=0,
    case ba_session:published_status() of
        #{state := authorized} when Quiet -> ba_gossip:promise(<<"health:",Id/binary>>,W);
        #{state := authorized} -> ba_gossip:observe(session,<<"chat:",Id/binary>>,
            #{<<"text">> => Text,<<"level">> => <<"trace">>,<<"trace">> => W});
        _ -> ok
    end,
    logger:debug(#{event => audio_trace,trace => W}),
    add_trace(Id,Author,Text,erlang:system_time(second),W,S).
add_trace(Id,Author,Text,At,W,#{debug := D}=S) ->
    Entry=#{id => Id,sender => Author,text => Text,time => At,level => debug,trace_level => trace,trace => W},
    S#{debug := lists:sublist([Entry|[E || E <- D,(maps:get(id,E)=/=Id orelse maps:get(sender,E)=/=Author)]],100)}.
