%% A bounded set of independent Reception connections; no membership authority here.
-module(ba_reception).
-behaviour(gen_server).
-export([start_link/0,reset/0,configure/4,advertise/1,lookup/2,send/3,status/0]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
reset() -> gen_server:call(ba_session_scope:ref(?MODULE),reset).
configure(Session,URLs,Primary,Routes) -> gen_server:call(ba_session_scope:ref(?MODULE),{configure,Session,URLs,Primary,Routes}).
advertise(Cap) -> gen_server:call(ba_session_scope:ref(?MODULE),{advertise,Cap}).
%% Nothing here waits on a Reception connection (AGENTS.md, Nothing waits):
%% each ba_reception_connection pushes connected/disconnected/presence/error, this process
%% keeps that view, answers status and send from it at once and hands frames
%% to a connected ba_reception_connection as casts. A Reception that cannot be reached is an
%% ordinary condition: {error,unavailable}.
%% A lookup waits for Reception's answer in the caller, never in this process.
lookup(URL,Cap) ->
    try gen_server:call(ba_session_scope:ref(?MODULE),{lookup,URL,Cap}) of
        {ok,Pid,Session} -> gen_server:call(Pid,{lookup,Session,Cap},4000);
        Error -> Error
    catch exit:_ -> {error,reception_unavailable} end.
send(To,Type,Packet) ->
    case published() of
        #{send := S} ->
            case route_packet(To,Type,Packet,S) of
                {error,unavailable}=Error -> gen_server:cast(ba_session_scope:ref(?MODULE),send_failed),Error;
                Reply -> Reply
            end;
        _ -> {error,unavailable}
    end.
status() ->
    case published() of
        #{status := Status,send := S} ->
            Status#{connections := maps:from_list([{URL,view(URL,S)} || URL <- maps:get(urls,S)])};
        _ -> #{}
    end.
published() ->
    case ba_published_state:read(ba_reception_state) of
        {ok,#{value := Published}} -> Published;
        unknown -> #{}
    end.
init([]) ->
    true = ba_settings:env("BA_IDENTITY_SEED") =/= false,
    true = ba_settings:env("BA_STATE_DIR") =/= false,
    {Public,_} = ba_authentication:identity(),Id = binary:encode_hex(Public),
    _=ba_published_state:open(ba_reception_state),
    Saved = ba_device_store:load(receptions,#{id => Id,mailbox => fresh()}),
    Id = maps:get(id,Saved),
    {ok,#{id => Id,mailbox => maps:get(mailbox,Saved),session => maps:get(session,Saved,undefined),
          primary => maps:get(primary,Saved,undefined),urls => maps:get(urls,Saved,[]),
          routes => maps:get(routes,Saved,#{}),aliases => [],bound => #{},rejected => 0,views => #{},retry => undefined},{continue,bind}}.
handle_continue(bind,S) -> {noreply,publish(repair(S))}.
handle_call(Request,From,S) ->
    {reply,Reply,Next}=on_call(Request,From,S),
    {reply,Reply,publish(S,Next)}.
handle_info(Message,S) ->
    {noreply,Next}=on_info(Message,S),
    {noreply,publish(S,Next)}.
publish(S,S) -> S;
publish(_,Next) -> publish(Next).
publish(S) ->
    Views=maps:from_list([{URL,view(URL,S)} || URL <- maps:get(urls,S)]),
    Status=#{id => maps:get(id,S),connections => Views,rejected => maps:get(rejected,S),diagnostics => ba_diagnostics:view(S)},
    Routes=(maps:with([routes,aliases,primary,session,urls,bound],S))#{views => Views},
    ok=ba_published_state:publish(ba_reception_state,#{status => Status,send => Routes}),S.

on_call(reset,_,S) ->
    [gen_server:cast(P,{detach,self()}) || P <- maps:values(ba_reception_sup:connections())],
    {reply,ok,cancel_retry(S#{mailbox := fresh(),session := undefined,primary := undefined,
        urls := [],routes := #{},aliases := [],bound := #{}})};
on_call({advertise,Cap},_,S) ->
    true=ba_hex:valid(Cap,32),
    {reply,ok,repair(S#{aliases := lists:usort([Cap|maps:get(aliases,S)]),bound := #{}})};
on_call({lookup,URL,Cap},_,S) ->
    Result=try
        true=lists:member(URL,maps:get(urls,S)),true=ba_hex:valid(Cap,32),
        true=connected(URL,S),
        {ok,maps:get(URL,ba_reception_sup:connections()),maps:get(session,S)}
    catch _:_ -> {error,reception_unavailable} end,
    {reply,Result,S};
on_call({configure,Session,URLs,Primary,Routes},_,S) ->
    true = ba_hex:valid(Session,32),
    true = is_list(URLs) andalso length(URLs) > 0 andalso length(URLs) =< 4,
    true = length(lists:usort(URLs)) =:= length(URLs),
    true = lists:member(Primary,URLs),
    true = lists:all(fun ba_reception_connection:valid_url/1,URLs),
    true = is_map(Routes) andalso map_size(Routes) =< 16,
    maps:foreach(fun(Id,R) -> true = ba_hex:valid(Id,64),valid_route(R,URLs) end,Routes),
    Saved = maps:with([id,mailbox],S),
    ok = ba_device_store:save(receptions,Saved#{session => Session,urls => URLs,primary => Primary,routes => Routes}),
    Next = S#{session := Session,primary := Primary,urls := URLs,routes := Routes,bound := #{}},
    {reply,ok,repair(Next)};
on_call(_,_,S) -> {reply,{error,unsupported},S}.

%% Read a consistent route and connection view and queue the frame on the
%% existing connection process. Gossip need not wait for this Session worker.
route_packet(To,Type,Packet,S) ->
    case {maps:find(To,maps:get(routes,S)),maps:get(aliases,S)} of
        {{ok,Route},_} -> send_route(To,Route,Type,Packet,S);
        {error,[Cap|_]} -> send_route(To,#{<<"reception">> => maps:get(primary,S),<<"mailbox">> => Cap},Type,Packet,S);
        {error,[]} -> {error,no_route}
    end.
send_route(To,Route,Type,Packet,S) ->
    try
        true = ba_hex:valid(To,64),false = ba_device_state:blocked(To),
        true = is_binary(Packet) andalso byte_size(Packet) =< 32768,
        true = Type =:= <<"session_gossip">>,
        valid_route(Route,maps:get(urls,S)),
        Preferred=maps:get(<<"reception">>,Route),
        URLs=[Preferred|lists:delete(Preferred,maps:get(urls,S))],
        Body=#{<<"type">> => Type,<<"session">> => maps:get(session,S),<<"packet">> => Packet},
        send_available([URL || URL <- URLs,connected(URL,S)],maps:get(bound,S),
                       To,maps:get(<<"mailbox">>,Route),Body)
    catch _:_ -> {error,unavailable} end.

handle_cast(send_failed,S) -> {noreply,publish(ba_diagnostics:count(route_unavailable,S))};
handle_cast(_,S) -> {noreply,S}.
on_info({reception,URL,{delivery,From,Cap,Payload}},#{session := Session} = S) ->
    case ba_device_state:blocked(From) orelse
         not (Cap=:=maps:get(mailbox,S) orelse lists:member(Cap,maps:get(aliases,S))) of
        true -> {noreply,ba_diagnostics:count(peer_excluded,S)};
        false -> delivery(URL,From,Payload,Session,S)
    end;
on_info({reception,URL,Event},S0) ->
    Views = maps:get(views,S0),
    S1 = S0#{views := Views#{URL => observe(Event,view(URL,S0))}},
    %% A new connection reopens this Session's mailboxes; a repeated
    %% connected (sent on every open) changes nothing.
    S = case Event =:= connected andalso not connected(URL,S0) of
        true -> repair(S1#{bound := maps:remove(URL,maps:get(bound,S1))});
        false -> S1
    end,
    [notify(ba_gossip,{reception_event,URL,connected}) || Event=:=connected],
    notify(ba_session,{reception_event,URL,Event}),{noreply,S};
%% A connection process that dies sends no disconnected: its view is cleared
%% here, so nothing reads a dead connection as live, and repair binds the
%% supervisor's replacement.
on_info({{connection_down,URL},_,process,Pid,_},S0) ->
    case maps:get(URL,maps:get(bound,S0),undefined) of
        Pid ->
            {noreply,S}=on_info({reception,URL,disconnected},S0#{bound := maps:remove(URL,maps:get(bound,S0))}),
            {noreply,repair(S)};
        _ -> {noreply,S0}
    end;
on_info({timeout,Ref,repair},#{retry := Ref}=S) ->
    {noreply,repair(S#{retry := undefined})};
on_info(_,S) -> {noreply,S}.
valid_route(#{<<"reception">> := URL,<<"mailbox">> := Cap} = R,URLs) ->
    true = map_size(R) =:= 2,true = lists:member(URL,URLs),true = ba_hex:valid(Cap,32),ok.
notify(Name,Event) ->
    case ba_session_scope:whereis(Name) of
        undefined -> ok;
        Pid -> case process_info(Pid,message_queue_len) of
            {message_queue_len,N} when N < 64 -> Pid ! Event;
            _ -> {error,reception_recipient_overloaded}
        end
    end.
fresh() -> binary:encode_hex(crypto:strong_rand_bytes(16)).
terminate(_,_) ->
    [gen_server:cast(P,{detach,self()}) || P <- maps:values(ba_reception_sup:connections())],ok.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,primary],S);(log,_) -> [];(_,_) -> redacted end,Status).

repair(#{session := undefined}=S) -> cancel_retry(S);
repair(#{urls := URLs}=S) ->
    Existing = maps:filter(fun(_,Pid) -> is_process_alive(Pid) end,ba_reception_sup:connections()),
    [gen_server:cast(P,{detach,self()}) || {URL,P} <- maps:to_list(Existing),not lists:member(URL,URLs)],
    Bound = maps:from_list(lists:filtermap(fun(URL) ->
        P = case maps:find(URL,Existing) of
            {ok,Pid} -> Pid;
            error -> try ba_reception_sup:ensure(URL,#{owner => self(),url => URL}) catch exit:_ -> undefined end
        end,
        case is_pid(P) andalso is_process_alive(P) of
            false -> false;
            true when P=:=map_get(URL,map_get(bound,S)) -> {true,{URL,P}};
            true -> _ = erlang:monitor(process,P,[{tag,{connection_down,URL}}]),
                    gen_server:cast(P,{open,maps:get(session,S),maps:get(mailbox,S),self()}),
                    [gen_server:cast(P,{open,maps:get(session,S),Cap,self()}) || Cap <- maps:get(aliases,S)],
                    gen_server:cast(P,{watch,maps:keys(maps:get(routes,S)),self()}),
                    {true,{URL,P}}
        end
    end,URLs)),
    retry_missing(S#{bound := Bound},map_size(Bound)<length(URLs)).

%% After DOWN the supervisor may not have reaped the old child yet. Retry
%% only while a configured worker is missing, never while all are bound.
retry_missing(#{retry := undefined}=S,true) -> S#{retry := erlang:start_timer(1000,self(),repair)};
retry_missing(S,true) -> S;
retry_missing(S,false) -> cancel_retry(S).
cancel_retry(#{retry := undefined}=S) -> S;
cancel_retry(#{retry := Ref}=S) -> erlang:cancel_timer(Ref),S#{retry := undefined}.
%% A view counts as connected only while its bound connection process is alive
%% (a local check that never waits), even before that process's 'DOWN' arrives.
view(URL,S) ->
    V=maps:get(URL,maps:get(views,S),#{url => URL,connected => false,online => [],error => null}),
    case maps:get(URL,maps:get(bound,S),undefined) of
        P when is_pid(P) -> case is_process_alive(P) of true -> V;false -> V#{connected := false,online := []} end;
        _ -> V#{connected := false,online := []}
    end.
connected(URL,S) -> maps:get(connected,view(URL,S)).
observe(connected,V) -> V#{connected := true,error := null};
observe(disconnected,V) -> V#{connected := false,online := []};
observe({presence,Online},V) -> V#{online := Online};
observe({error,_,Error},V) -> V#{error := Error};
observe(_,V) -> V.
%% The first connected Reception takes it; ba_reception_connection drops a frame that finds
%% it disconnected after all (gossip repeats, Session control retries).
send_available([],_,_,_,_) -> {error,unavailable};
send_available([URL|Rest],Connections,To,Cap,Payload) ->
    case maps:find(URL,Connections) of
        {ok,Pid} -> gen_server:cast(Pid,{send,To,Cap,Payload});
        error -> send_available(Rest,Connections,To,Cap,Payload)
    end.

delivery(URL,From,Payload,Session,S) ->
    Delivery = case Payload of
        #{<<"type">> := Type,<<"session">> := Session,<<"packet">> := Packet} when map_size(Payload) =:= 3 ->
            Target = case Type of <<"session_gossip">> -> ba_gossip;_ -> undefined end,
            case Target =/= undefined andalso is_binary(Packet) andalso byte_size(Packet) =< 32768 of
                true -> notify(Target,{reception_delivery,URL,From,Packet});
                false -> {error,invalid_reception_payload}
            end;
        _ -> {error,invalid_reception_payload}
    end,
    Next = case Delivery of {error,R} -> ba_diagnostics:count(R,S);_ -> S end,
    {noreply,Next}.

