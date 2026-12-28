%% Record slow operations, scheduling delays and garbage collections.
%% A late timer measures scheduling delay in this observer only.
-module(swarm_stall).
-behaviour(gen_server).
-export([start_link/0,measure/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(TICK_MS,100).
-define(LATE_MS,250).     % a timer this late, or a process running this long

start_link() -> gen_server:start_link({local,swarm_stall},?MODULE,[],[]).

%% Deliberately labelled call sites only. Elapsed time includes waiting and GC.
%% Never retain arguments, results, process stacks or media data.
measure({M,F,A},Fun) when is_atom(M),is_atom(F),is_integer(A),A>=0,is_function(Fun,0) ->
    Started=erlang:system_time(millisecond),Mono=erlang:monotonic_time(millisecond),
    Before=queue_size(self()),
    try Fun()
    after
        Elapsed=erlang:monotonic_time(millisecond)-Mono,
        case Elapsed>=?LATE_MS of
            true -> graph(swarm_session_scope:current(),operation,
                #{module => atom_to_binary(M),function => atom_to_binary(F),arity => A,
                  started_ms => Started,duration_ms => Elapsed,threshold_ms => ?LATE_MS,
                  queue_before => Before,queue_after => queue_size(self()),queue_includes_deferred => true,
                  process => list_to_binary(pid_to_list(self())),started_estimated => false});
            false -> ok
        end
    end.
queue_size(Pid) ->
    case process_info(Pid,message_queue_len) of
        {message_queue_len,N} when Pid=:=self() -> N+case get(waiting) of W when is_integer(W) -> W;_ -> 0 end;
        {message_queue_len,N} -> N;
        _ -> undefined
    end.
graph(Scope,Reason,Details) ->
    %% A runtime-wide notice is copied to active Session histories, explicitly
    %% marked as lacking Session attribution. It proves no playback failure.
    %% Sent as a message: the history is in a part above this one.
    Stamp={erlang:monotonic_time(millisecond),erlang:system_time(millisecond)},
    try
        History=swarm_settings:component(stall_history),
        Scopes=case Scope of undefined -> swarm_session_scope:scopes(History);_ -> [Scope] end,
        [gen_server:cast(swarm_session_scope:name(Id,History),
            {event,Stamp,runtime_stall,Reason,Details#{session_specific => Scope=/=undefined}}) || Id <- Scopes],ok
    catch _:_ -> ok end.
process_scope(Pid) when is_pid(Pid) ->
    case process_info(Pid,{dictionary,swarm_session_scope}) of
        {_,no_session} -> undefined;
        {_,Scope} -> Scope;
        _ -> undefined
    end;
process_scope(_) -> undefined.
monitor_details(Pid,Info,Ms) ->
    Base=#{started_ms => erlang:system_time(millisecond)-Ms,duration_ms => Ms,
           threshold_ms => ?LATE_MS,process => case is_pid(Pid) of true -> list_to_binary(pid_to_list(Pid));false -> undefined end,
           queue_includes_deferred => false,queue_after => case is_pid(Pid) of true -> queue_size(Pid);false -> undefined end,
           started_estimated => true},
    case proplists:get_value(in,Info) of
        {M,F,A} when is_atom(M),is_atom(F),is_integer(A) ->
            Base#{module => atom_to_binary(M),function => atom_to_binary(F),arity => A};
        _ -> Base
    end.

init([]) ->
    _=erlang:system_monitor(self(),[{long_schedule,?LATE_MS},{long_gc,?LATE_MS}]),
    {ok,tick(erlang:monotonic_time(millisecond))}.
tick(Now) -> Due=Now+?TICK_MS,erlang:send_after(?TICK_MS,self(),{tick,Due}),Due.

handle_call(_,_,S) -> {reply,{error,unknown},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({tick,Due},_) ->
    Now=erlang:monotonic_time(millisecond),
    case Now-Due>=?LATE_MS of
        true ->
            graph(undefined,timer_late,#{duration_ms => Now-Due,
                started_ms => erlang:system_time(millisecond)-(Now-Due),started_estimated => true,
                threshold_ms => ?LATE_MS}),
            log(io_lib:format("Erlang timer ran ~p ms late.",[Now-Due]));
        false -> ok
    end,
    {noreply,tick(Now)};
handle_info({monitor,Pid,Kind,Info},S) when Kind=:=long_schedule;Kind=:=long_gc ->
    Ms=proplists:get_value(timeout,Info,0),
    graph(process_scope(Pid),Kind,monitor_details(Pid,Info,Ms)),
    Verb=case Kind of long_gc -> "garbage collection took"; long_schedule -> "ran without a break for" end,
    log(io_lib:format("~s ~s ~p ms.",[who(Pid),Verb,Ms])),
    {noreply,S};
handle_info(_,S) -> {noreply,S}.

%% The process by its registered name, else by the module it started in.
who(Pid) when is_pid(Pid) ->
    case process_info(Pid,[registered_name,initial_call]) of
        [{registered_name,Name},_] when is_atom(Name) -> io_lib:format("Erlang ~s",[Name]);
        [_,{initial_call,{M,_,_}}] -> io_lib:format("An Erlang process in ~s",[M]);
        _ -> "An Erlang process"
    end;
who(_) -> "An Erlang port".

log(Text) ->
    Line=iolist_to_binary(["System: ",Text]),
    logger:warning("~s",[Line]).
