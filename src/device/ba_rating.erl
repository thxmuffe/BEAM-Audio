%% How this Device is doing, in words every Device can compare. Speed: its own
%% listening delay against the others' and the Response time. Availability: how
%% late its own timer fires and how long its gossip queue is. Worked out every
%% 3 s at low priority from what is already measured, then published like any
%% other state. A poor Device stays in the Session; the others only stop
%% letting it steer Automatic Response time and may ask it for more detail.
-module(ba_rating).
-behaviour(gen_server).
-export([start_link/0,rate/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(TICK_MS,3000).
-define(HISTORY,5).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% Inputs: own delay (ms or none), the others' delays, the Response time (ms or none),
%% the worst timer lateness lately (ms), the gossip queue length.
rate(#{delay := Own,others := Others,response := Response,lag := Lag,queue := Queue}) ->
    #{speed => speed(Own,Others,Response),availability => availability(Lag,Queue)}.

speed(none,_,_) -> unknown;
speed(Own,_,Response) when is_number(Response),Own>Response -> poor;
speed(_,[],_) -> good;
speed(Own,Others,_) ->
    Mean=lists:sum(Others)/length(Others),
    if Own=<1.5*Mean+100 -> good;Own=<3*Mean+300 -> medium;true -> poor end.

availability(Lag,Queue) ->
    if Lag<100,Queue<100 -> good;Lag<500,Queue<1000 -> medium;true -> poor end.

%% ---- The process -----------------------------------------------------------------
init([]) ->
    process_flag(priority,low),
    ba_published_state:open(ba_rating_state),
    {ok,tick(#{lags => [],due => undefined})}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,#{lags := Lags,due := Due}=S) ->
    Late=max(0,erlang:monotonic_time(millisecond)-Due),
    Recent=lists:sublist([Late|Lags],?HISTORY),
    ba_published_state:publish(ba_rating_state,rate(inputs(Recent))),
    {noreply,tick(S#{lags := Recent})};
handle_info(_,S) -> {noreply,S}.

tick(S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    S#{due := erlang:monotonic_time(millisecond)+?TICK_MS}.

inputs(Lags) ->
    View=ba_response_time:view(),
    Own=case maps:get(measured_ms,View,null) of null -> none;Ms -> Ms end,
    #{delay => Own,
      others => [D || #{reported_delay_ms := D} <- maps:values(ba_response_time:delay_reports())],
      response => case maps:get(ready,View,false) of true -> maps:get(offset_ms,View);false -> none end,
      lag => lists:max(Lags),
      queue => case ba_session_scope:whereis(ba_gossip) of
          undefined -> 0;
          Pid -> case process_info(Pid,message_queue_len) of {message_queue_len,N} -> N;undefined -> 0 end
      end}.
