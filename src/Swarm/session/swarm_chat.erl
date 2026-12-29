%% Bounded text history for this Session: chat lines, each a signed gossip
%% record (`chat:<id>`, an hour long, so a Device that joins later sees the
%% last hour), plus
%% local info entries this Device derives from authenticated links and signed
%% privilege changes. Info entries are never sent; every Device derives its own.
%% Debug entries (presence, requests, by-design stops, debug lines others
%% send) are kept apart, bounded, and shown only when the person turns on debug
%% messages in chat. A line longer than one record goes as numbered parts and
%% is shown once all have arrived.
%%
%% Chat is a gossip lane: this module names its topics and their values
%% (swarm_gossip_owners), and this process alone, with its own queue, decides what
%% an arrived line means. The gossip process only hands the record over.
-module(swarm_chat).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([gossip_topic/1,gossip_event/1,gossip_text/2]).
-export([start_link/0,send/1,send/2,history/0,notice/4,trace/1,incident/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([parts/2]).
-endif.
-define(TRACE_INTERVAL_MS,15000).
%% Bytes of text in one record, so that it fits one datagram (swarm_gossip_record);
%% a longer line goes as at most this many numbered parts.
-define(TEXT_MAX,800).
-define(PARTS_MAX,16).
%% An hour: a Device that joins later sees the last hour.
-define(LIFETIME_MS,3600000).
start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).
send(Text) -> send(Text,message).
%% Level: message, for everyone; debug, shown only where debug lines are on.
send(Text,Level) when Level=:=message;Level=:=debug -> gen_server:call(swarm_session_scope:ref(?MODULE),{send,Text,Level}).

%% ---- Its gossip records; these run in the gossip process ----------------------------
gossip_topic(<<"chat:",Id:32/binary>>) ->
    true=swarm_hex:valid(Id,32),{chat,conversation,?LIFETIME_MS,fun line_value/1};
%% One part of a longer line: chat:<id>:<n>, n from 1; each part says how many
%% there are (of), and Devices show the line once all have arrived.
gossip_topic(<<"chat:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=swarm_hex:valid(Id,32),Part=binary_to_integer(N),
    true=Part>=1 andalso Part=<?PARTS_MAX andalso N=:=integer_to_binary(Part),
    {chat,conversation,?LIFETIME_MS,fun part_value/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,Record}) ->
    case swarm_session_scope:whereis(?MODULE) of undefined -> ok;Chat -> Chat ! {gossip,Record},ok end;
gossip_event(_) -> ok.

%% "! " marks an error in the Monitor's trace.
gossip_text(_,#{<<"text">> := Line}) -> case is_crash(Line) of true -> <<"! ",Line/binary>>;false -> Line end.

line_value(#{<<"text">> := Text,<<"level">> := <<"trace">>,<<"trace">> := Trace}=V) when map_size(V)=:=3 ->
    ok=line_value(#{<<"text">> => Text}),ok=swarm_trace:validate(Trace);
%% A debug line: shown only on Devices with debug lines on.
line_value(#{<<"level">> := <<"debug">>}=V) when map_size(V)=:=2 -> line_value(maps:remove(<<"level">>,V));
line_value(#{<<"text">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)>0,byte_size(Text)=<?TEXT_MAX ->
    true=is_list(unicode:characters_to_list(Text)),ok.
part_value(#{<<"of">> := Of}=V) when is_integer(Of),Of>=2,Of=<?PARTS_MAX,not is_map_key(<<"trace">>,V) ->
    line_value(maps:remove(<<"of">>,V)).

%% ---- The lane's process --------------------------------------------------------------
history() ->
    swarm_published_state:get(swarm_chat_state,[],[]).
%% Level error is shown red, and under the bell of the Device it is about.
notice(Topic,Subject,Text,Level) when Level=:=info;Level=:=error;Level=:=debug ->
    gen_server:cast(swarm_session_scope:ref(?MODULE),{notice,Topic,Subject,Text,Level}).
%% Debug is opt-in. Only problems go to trace chat.
debug_on() -> swarm_settings:get(debug,false)=:=true.
%% An incident (swarm_trace:emit/2): a measurement and a chat trace.
incident(Reason,Fields) ->
    swarm_measurements:record(<<"audio.incident">>,Fields#{reason => Reason}),
    trace(Fields#{reason => Reason,confidence => maps:get(confidence,Fields,<<"observed">>),
        session_us => maps:get(session_us,Fields,erlang:system_time(microsecond))}).
trace(Fields) ->
    case debug_on() andalso swarm_session_scope:whereis(?MODULE) of
        P when is_pid(P) -> gen_server:cast(P,{trace,Fields});
        _ -> ok
    end.
init([]) ->
    process_flag(trap_exit,true),
    _=swarm_published_state:open(swarm_chat_state),
    %% One shared handler dispatches notices to the reporting Session.

    logger:add_handler(swarm_chat,swarm_crash_notices,#{level => error,config => #{recipient => self()}}),
    %% Membership starts first; ask for its current view so the baseline is the
    %% Session as this Device first saw it and every later member is a join.
    self() ! resync,
    %% Lines that came while this process was not running, after a crash all of the last hour.
    swarm_gossip:replay(<<"chat:">>),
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
    swarm_published_state:publish(swarm_chat_state,lists:reverse(M)++lists:reverse(D)).

%% A line of up to PARTS_MAX records' text.
on_call({send,Text,Level},_,S) when is_binary(Text),byte_size(Text)>0 ->
    case is_list(unicode:characters_to_list(Text)) of
        false -> {reply,{error,invalid_text},S};
        true when byte_size(Text)>?TEXT_MAX*?PARTS_MAX -> {reply,{error,<<"This message is too long to send.">>},S};
        true -> {Reply,Next}=publish(Text,Level,S),{reply,Reply,Next}
    end;
on_call(_,_,S) -> {reply,{error,invalid_text},S}.
on_cast({notice,Topic,Subject,Text,info},S) ->
    {noreply,info(Subject,Text,#{topic => Topic},S)};
on_cast({notice,Topic,Subject,Text,debug},S) ->
    {noreply,debug(Subject,Text,#{topic => Topic},S)};
on_cast({notice,Topic,Subject,Text,error},S) ->
    logger:warning(#{event => session_error,device => Subject,text => Text}),
    {noreply,info(Subject,Text,#{topic => Topic,level => error},S)};
on_cast({trace,Fields},S) ->
    W=swarm_trace:wire(Fields),Reason=maps:get(<<"reason">>,W),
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
            {noreply,trace_timer(maps:remove(trace_timer,maps:remove(trace_faults,S#{trace_pending => #{},trace_overflow => 0,
                trace_at_ms => erlang:monotonic_time(millisecond)})))}
    end;
on_info(send_report,S0) ->
    S=maps:remove(trace_timer,S0),
    Now=erlang:monotonic_time(millisecond),
    Events=maps:values(maps:get(trace_pending,S,#{})),Overflow=maps:get(trace_overflow,S,0),
    Window=Now-maps:get(trace_at_ms,S,Now-?TRACE_INTERVAL_MS),
    {Report,Faults}=swarm_trace:report(Window,Events,Overflow,maps:get(trace_faults,S,{[],0})),
    Next=case Report of none -> S;W -> publish_trace(W,S) end,
    {noreply,trace_timer(Next#{trace_faults => Faults,trace_pending => #{},trace_overflow => 0,trace_at_ms => Now})};
%% A line or a part, from gossip. In any order, and again after a replay.
on_info({gossip,#{author := A,topic := <<"chat:",Id:32/binary,Part/binary>>,value := #{<<"text">> := Text}=V,revision := Rev}},S) ->
    At=Rev div 1000,
    Level=case V of #{<<"level">> := <<"debug">>} -> debug;_ -> message end,
    case {Part,V} of
        {<<>>,#{<<"trace">> := Trace}} -> on_info({trace_line,A,Id,Text,At,Trace},S);
        {<<>>,_} -> on_info({chat_line,A,Id,Text,Level,At},S);
        {<<":",N/binary>>,#{<<"of">> := Of}} -> on_info({chat_part,A,Id,binary_to_integer(N),Of,Text,Level,At},S)
    end;
on_info({trace_line,Author,Id,Text,At,W},S) ->
    case swarm_exclusions:blocked(Author) of
        true -> {noreply,S};
        false -> {noreply,add_trace(Id,Author,Text,At,W,S)}
    end;
on_info(resync,S) ->
    case swarm_session_scope:whereis(swarm_session) of undefined -> ok;_ -> swarm_session:resend_chat() end,
    {noreply,S};
on_info({swarm_crash_notice,Text},S) ->
    %% This worker may wait on the ordinary chat API; the failing process never
    %% does. Lost membership/transport simply drops this one attempt.
    {noreply,try publish(Text,message,S) of {_,Next} -> Next catch _:_ -> S end};
%% A worker stopped itself for a reason of its own: by design, so debug only.
on_info({swarm_debug_notice,Text},S) ->
    Description=unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(Text),min(100,byte_size(Text)))),
    on_cast({trace,#{reason => <<"runtime_notice">>,stage => <<"runtime">>,description => Description}},S);
%% Another Device's line, from gossip; lines from Devices this one excluded are not shown.
on_info({chat_line,Author,Id,Text,Level,At},S) ->
    case swarm_exclusions:blocked(Author) of
        true -> {noreply,S};
        false -> {noreply,line(Id,Author,Text,Level,At,S)}
    end;
%% One part of a longer line: kept until all have arrived, then shown as one.
on_info({chat_part,Author,Id,N,Of,Text,Level,At},S) when N=<Of ->
    Parts=maps:get(parts,S,#{}),
    Line=maps:get({Author,Id},Parts,#{count => Of,level => Level,at => At,texts => #{}}),
    case Line of
        #{count := Of,level := Level,texts := Texts} when map_size(Texts)+1=:=Of,not is_map_key(N,Texts) ->
            Whole=iolist_to_binary([T || {_,T} <- lists:sort(maps:to_list(Texts#{N => Text}))]),
            on_info({chat_line,Author,Id,Whole,Level,At},S#{parts => maps:remove({Author,Id},Parts)});
        #{count := Of,level := Level,texts := Texts} ->
            {noreply,S#{parts => keep_parts({Author,Id},Line#{texts := Texts#{N => Text}},Parts)}};
        _ -> {noreply,S}
    end;
%% Privileges affect everyone, so each signed change is shown to everyone.
%% A request waits for an answer from a Device that can give rights.
on_info({privilege_requested,Device,Wire},S) ->
    Text=case [T || {Privilege,T} <- [{on_air,<<"asks to go on air">>},{grant,<<"asks for the right to give and take rights">>},
                                      {ban,<<"asks for the right to ban Devices">>}],swarm_privileges:wire(Privilege)=:=Wire] of
        [T] -> T;[] -> <<"asks for a right">> end,
    {noreply,debug(Device,Text,S)};
%% A Device starts or stops sending sound to the Session (seen locally).
on_info({on_air,{Bridge,_,Name},true},S) -> {noreply,info(Bridge,<<"is passing on ",Name/binary,"'s broadcast from another Session">>,S)};
on_info({on_air,{Bridge,_,Name},false},S) -> {noreply,debug(Bridge,<<"stopped passing on ",Name/binary,"'s broadcast">>,S)};
on_info({on_air,Device,true},S) -> {noreply,info(Device,<<"is going on air">>,S)};
on_info({on_air,Device,false},S) -> {noreply,debug(Device,<<"went off air">>,S)};
on_info({session_privileges,New},#{privileges := undefined}=S) -> {noreply,S#{privileges := New}};
%% Shown to users: a Device joining (new signed member) and privileges gained.
%% Losses and removals are debug-level, like presence.
on_info({session_privileges,New},#{privileges := Old}=S) ->
    Joined=[{info,Id,<<"joined the Session">>} || Id <- lists:sort(maps:keys(New)),not maps:is_key(Id,Old)],
    Changes=[{Level,Id,Text} || Id <- lists:sort(maps:keys(New)),maps:is_key(Id,Old),{Privilege,Gained,Lost,GainLevel} <- named(),
        {Had,Has} <- [{swarm_privileges:has(Privilege,maps:get(Id,Old)),swarm_privileges:has(Privilege,maps:get(Id,New))}],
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
    Entry=#{id => swarm_hex:random(16),sender => Subject,text => Text,
            time => erlang:system_time(second),level => info},
    S#{messages := lists:sublist([maps:merge(Entry,Fields)|M],200)}.
%% Shown only with debug messages on; also OTP Logger at debug level.
debug(Subject,Text,S) -> debug(Subject,Text,#{},S).
debug(Subject,Text,Fields,#{debug := D}=S) ->
    logger:debug(#{event => session_notice,device => Subject,text => Text}),
    Entry=#{id => swarm_hex:random(16),sender => Subject,text => Text,
            time => erlang:system_time(second),level => debug},
    S#{debug := lists:sublist([maps:merge(Fields,Entry)|D],100)}.
terminate(_,_) ->
    Other=[P || P <- swarm_session_scope:all(swarm_chat),P=/=self()],
    Default=erlang:whereis(swarm_chat),
    case Other=:=[] andalso (Default=:=undefined orelse Default=:=self()) of
        true -> logger:remove_handler(swarm_chat);false -> ok end,ok.

publish(Text,Level,S) ->
    Id=swarm_hex:random(16),
    Self=swarm_authentication:device_id(),
    case swarm_session:published_status() of
        #{state := authorized} ->
            Value=case Level of debug -> #{<<"level">> => <<"debug">>};message -> #{} end,
            case parts(Text,?TEXT_MAX) of
                [_] -> swarm_gossip:observe(session,<<"chat:",Id/binary>>,Value#{<<"text">> => Text});
                Parts ->
                    Of=length(Parts),
                    [swarm_gossip:observe(session,<<"chat:",Id/binary,":",(integer_to_binary(N))/binary>>,
                        Value#{<<"text">> => Part,<<"of">> => Of}) || {N,Part} <- lists:enumerate(Parts)]
            end,
            {ok,line(Id,Self,Text,Level,erlang:system_time(second),S)};
        _ -> {{error,no_authorized_membership},S}
    end.
%% Text cut into parts of at most Max bytes, never inside a character.
parts(Text,Max) -> parts(Text,Max,<<>>,[]).
parts(<<>>,_,Part,Acc) -> lists:reverse([Part|Acc]);
parts(<<C/utf8,Rest/binary>>,Max,Part,Acc) ->
    Char= <<C/utf8>>,
    case byte_size(Part)+byte_size(Char)>Max of
        true -> parts(Rest,Max,Char,[Part|Acc]);
        false -> parts(Rest,Max,<<Part/binary,Char/binary>>,Acc)
    end.
%% At most 64 lines wait for parts; the oldest goes first.
keep_parts(Key,Line,Parts) when map_size(Parts)<64 orelse is_map_key(Key,Parts) -> Parts#{Key => Line};
keep_parts(Key,Line,Parts) ->
    {_,Oldest}=lists:min([{At,K} || {K,#{at := At}} <- maps:to_list(Parts)]),
    (maps:remove(Oldest,Parts))#{Key => Line}.
line(Id,Author,Text,message,At,#{messages := M}=S) -> S#{messages := add(Id,Author,Text,At,M)};
line(Id,Author,Text,debug,At,#{debug := D}=S) ->
    case lists:any(fun(E) -> maps:get(id,E)=:=Id andalso maps:get(sender,E)=:=Author end,D) of
        true -> S;
        false -> S#{debug := lists:sublist([#{id => Id,sender => Author,text => Text,time => At,level => debug}|D],100)}
    end.
add(Id,Peer,Text,At,S) ->
    case lists:any(fun(M) -> maps:get(id,M)=:=Id andalso maps:get(sender,M)=:=Peer end,S) of
        true -> S;
        false -> lists:sublist([with_level(#{id => Id,sender => Peer,text => Text,time => At})|S],200)
    end.
%% A crash summary (swarm_crash_notices) travels as an ordinary line; it is an error.
with_level(#{text := Text}=Line) -> case is_crash(Text) of true -> Line#{level => error};false -> Line end.
is_crash(<<"System: ",Text/binary>>) -> binary:match(Text,<<" stopped (">>)=/=nomatch;
is_crash(_) -> false.

%% Trace entries retain the existing debug display level; trace_level and the
%% structured fields distinguish them without adding UI settings or controls.
trace_timer(#{trace_timer := _}=S) -> S;
trace_timer(S) ->
    Timer=erlang:send_after(?TRACE_INTERVAL_MS,self(),flush_trace),
    S#{trace_timer => Timer,trace_at_ms => maps:get(trace_at_ms,S,erlang:monotonic_time(millisecond))}.
publish_trace(W,S) ->
    Text=swarm_trace:text(W),Id=swarm_hex:random(16),
    Author=swarm_authentication:device_id(),
    case swarm_session:published_status() of
        #{state := authorized} -> swarm_gossip:observe(session,<<"chat:",Id/binary>>,
            #{<<"text">> => Text,<<"level">> => <<"trace">>,<<"trace">> => W});
        _ -> ok
    end,
    logger:debug(#{event => audio_trace,trace => W}),
    add_trace(Id,Author,Text,erlang:system_time(second),W,S).
add_trace(Id,Author,Text,At,W,#{debug := D}=S) ->
    Entry=#{id => Id,sender => Author,text => Text,time => At,level => debug,trace_level => trace,trace => W},
    S#{debug := lists:sublist([Entry|[E || E <- D,(maps:get(id,E)=/=Id orelse maps:get(sender,E)=/=Author)]],100)}.
