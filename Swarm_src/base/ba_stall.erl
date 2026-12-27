%% Where time goes missing. A stall in the page, Erlang or the audio engine looks
%% the same to the listener: chopped sound. Runtime stalls are recorded in the
%% observation graph and runtime log. Engine diagnostics without a complete
%% graph equivalent retain their debug chat notice.
%%   - Erlang: a late timer measures scheduling delay in this observer. It does
%%     not establish that every process waited. A long scheduling slice or a long
%%     garbage collection, is named by module, never by its data.
%%   - Engine: its once-a-second report carries the longest gap between speaker
%%     callbacks, between packet-thread turns, and how long the report itself
%%     waited for the packet thread.
-module(ba_stall).
-behaviour(gen_server).
-export([start_link/0,engine/1,measure/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(TICK_MS,100).
-define(LATE_MS,250).     % a timer this late, or a process running this long
-define(CALLBACK_MS,60).  % speaker callbacks are normally 5-25 ms apart
-define(PACKET_MS,100).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

%% Deliberately labelled call sites only. Elapsed time includes waiting and GC.
%% Never retain arguments, results, process stacks or media data.
measure({M,F,A},Fun) when is_atom(M),is_atom(F),is_integer(A),A>=0,is_function(Fun,0) ->
    Started=erlang:system_time(millisecond),Mono=erlang:monotonic_time(millisecond),
    Before=queue_size(self()),
    try Fun()
    after
        Elapsed=erlang:monotonic_time(millisecond)-Mono,
        case Elapsed>=?LATE_MS of
            true -> graph(ba_session_scope:current(),operation,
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
    Scopes=case Scope of undefined -> ba_session_scope:scopes(ba_stream_history);_ -> [Scope] end,
    try
        [gen_server:cast(ba_session_scope:name(Id,ba_stream_history),
            {event,Stamp,runtime_stall,Reason,Details#{session_specific => Scope=/=undefined}}) || Id <- Scopes],ok
    catch _:_ -> ok end.
process_scope(Pid) when is_pid(Pid) ->
    case process_info(Pid,{dictionary,ba_session_scope}) of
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

%% The engine's per-second counters (ba_audio_engine): report what exceeds a limit.
engine(#{render_gap_ms := Render,packet_gap_ms := Packet,report_wait_ms := Wait}) ->
    case [{T,Ms} || {T,Ms,Limit} <- [{"speaker callbacks",Render,?CALLBACK_MS},{"packet thread",Packet,?PACKET_MS},
                                     {"engine report",Wait,?PACKET_MS}],Ms>=Limit] of
        [] -> ok;
        Late -> note(["Audio engine waited: ",lists:join(", ",[io_lib:format("~s ~p ms",[T,Ms]) || {T,Ms} <- Late]),"."])
    end;
engine(_) -> ok.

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
    logger:warning("~s",[Line]),Line.

%% Engine diagnostics still carry information absent from the graph.
note(Text) ->
    Line=log(Text),
    [Chat ! {ba_debug_notice,Line} || Chat <- ba_session_scope:all(ba_chat)],
    ok.
