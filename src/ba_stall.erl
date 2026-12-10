%% Where time goes missing. A stall in the page, Erlang or the audio engine looks
%% the same to the listener: chopped sound. This reports each one as a debug line
%% in chat (shown with "Show debug messages"), naming which part waited, so a
%% single bad moment on a phone says where to look.
%%   - Erlang: a timer that fires late means every Erlang process waited (the
%%     iPhone runs one scheduler). A process that held the scheduler, or a long
%%     garbage collection, is named by module, never by its data.
%%   - Engine: its once-a-second report carries the longest gap between speaker
%%     callbacks, between packet-thread turns, and how long the report itself
%%     waited for the packet thread.
-module(ba_stall).
-behaviour(gen_server).
-export([start_link/0,engine/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(TICK_MS,100).
-define(LATE_MS,250).     % a timer this late, or a process running this long
-define(CALLBACK_MS,60).  % speaker callbacks are normally 5-25 ms apart
-define(PACKET_MS,100).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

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
    [note(io_lib:format("Erlang ran ~p ms late: every process waited.",[Now-Due])) || Now-Due>=?LATE_MS],
    {noreply,tick(Now)};
handle_info({monitor,Pid,Kind,Info},S) when Kind=:=long_schedule;Kind=:=long_gc ->
    Ms=proplists:get_value(timeout,Info,0),
    Verb=case Kind of long_gc -> "garbage collection took"; long_schedule -> "ran without a break for" end,
    note(io_lib:format("~s ~s ~p ms.",[who(Pid),Verb,Ms])),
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

%% To every open Session's chat, as a debug line (the by-design stops use this path).
note(Text) ->
    Line=iolist_to_binary(["System: ",Text]),
    logger:warning("~s",[Line]),
    [Chat ! {ba_debug_notice,Line} || Chat <- ba_session_scope:all(ba_chat)],
    ok.
