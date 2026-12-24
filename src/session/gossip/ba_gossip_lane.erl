%% One lane's queue to the outside (DESIGN section 9, point 13). The road
%% (ba_gossip) puts what it accepted here and goes on; this process gives each
%% record to the module that owns its topic, which tells the process doing the
%% work. So the road never runs an owner's code, and one lane never waits for
%% another.
%%
%% With a worker named, records are handed over one at a time, as the worker
%% gets to them. The rest wait here, outside the queue the worker shares with
%% this Device's own requests: a newer revision takes the place of the one
%% waiting, and a record whose lifetime ends meanwhile is dropped. No order is
%% promised, as nowhere in gossip.
-module(ba_gossip_lane).
-behaviour(gen_server).
-export([start_link/2,send/3,longest_queue/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).

%% Lane is also the name it is registered under; Worker a role or none.
-spec start_link(atom(),atom()) -> gen_server:start_ret().
start_link(Lane,Worker) -> gen_server:start_link(ba_session_scope:registration(Lane),?MODULE,{Lane,Worker},[]).

%% From the road: never waits. A lane that is not running gets what stands
%% when it starts (init/1).
send(Lane,Owner,Event) ->
    case ba_session_scope:whereis(Lane) of undefined -> ok;Pid -> Pid ! {gossip,Owner,Event},ok end.

%% The longest message queue among these processes: how far behind this Device is.
longest_queue(Roles) ->
    lists:max([0|[N || Role <- Roles,Pid <- [ba_session_scope:whereis(Role)],is_pid(Pid),
                       {message_queue_len,N} <- [process_info(Pid,message_queue_len)]]]).

init({Lane,Worker}) ->
    ba_gossip:replay_lane(Lane),
    {ok,#{worker => Worker,taking => undefined,order => queue:new(),held => #{}}}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info({gossip,Owner,Event},S) -> {noreply,hand_over(hold(Owner,Event,S))};
%% The worker took the last record, or stopped; then it asks for what stands.
handle_info(Message,#{taking := Request}=S) when Request=/=undefined ->
    case gen_server:check_response(Message,Request) of
        no_reply -> {noreply,S};
        _ -> {noreply,hand_over(S#{taking := undefined})}
    end;
handle_info(_,S) -> {noreply,S}.

format_status(Status) -> maps:map(fun(state,#{held := Held}) -> #{waiting => map_size(Held)};(log,_) -> [];(_,_) -> redacted end,Status).

hold(Owner,Event,#{order := Order,held := Held}=S) ->
    Key=key(Event),
    case Held of
        #{Key := {_,Waiting}} ->
            case revision(Event)>revision(Waiting) of
                true -> S#{held := Held#{Key := {Owner,Event}}};
                false -> S
            end;
        _ -> S#{order := queue:in(Key,Order),held := Held#{Key => {Owner,Event}}}
    end.

%% Only the newest revision of what stands counts; every other record is news.
key({Stage,#{author := Author,subject := Subject,topic := Topic}}) ->
    case ba_gossip_record:stands(ba_gossip_record:topic(Topic)) of
        true -> {Stage,Author,Subject,Topic};
        false -> make_ref()
    end;
key(_) -> make_ref().
revision({_,#{revision := Rev}}) -> Rev.

hand_over(#{taking := undefined,order := Order,held := Held,worker := Worker}=S) ->
    case queue:out(Order) of
        {empty,_} -> S;
        {{value,Key},Rest} ->
            {{Owner,Event},Left}=maps:take(Key,Held),
            Next=S#{order := Rest,held := Left},
            case current(Event) of
                true -> tell(Owner,Event),hand_over(Next#{taking := taking(Worker)});
                false -> hand_over(Next)
            end
    end;
hand_over(S) -> S.

current({_,#{topic := Topic,value := Value,revision := Rev}}) ->
    ba_gossip_record:alive(Topic,Value,Rev,erlang:system_time(millisecond));
current(_) -> true.

%% One record an owner fails on is logged and left; the lane goes on.
tell(Owner,Event) ->
    try Owner:gossip_event(Event)
    catch Class:Why:Stack ->
        logger:error("~p failed on a gossip record: ~p:~p ~p",[Owner,Class,Why,[{M,F,L} || {M,F,_,L} <- Stack]])
    end.

taking(none) -> undefined;
taking(Worker) ->
    case ba_session_scope:whereis(Worker) of
        undefined -> undefined;
        Pid -> gen_server:send_request(Pid,gossip_taken)
    end.
