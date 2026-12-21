%% How this Device is doing, in words every Device can compare. Delay: its own
%% listening delay against the others' and the Response time (quick, average,
%% slow). Availability: how late its own timer fires and how long its gossip
%% queue is (free, working, busy). Worked out every 3 s at low priority from
%% what is already measured. A rating travels as the position of its word in
%% these lists (an enum), and only the screen needs the word. A slow or busy
%% Device stays in the Session; the others only stop letting it steer
%% Automatic Response time and may ask it for more detail.
-module(ba_rating).
-behaviour(gen_server).
-behaviour(ba_gossip_owners).
-export([start_link/0,rate/1,wire/1,valid/1,words/1]).
-export([gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-type rating() :: #{delay := quick | average | slow | unknown,
                    availability := free | working | busy}.
-define(TICK_MS,3000).
-define(HISTORY,5).
-define(DELAY,[quick,average,slow]).
-define(AVAILABILITY,[free,working,busy]).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% Its gossip record (ba_gossip_owners): how this Device is doing, told to its
%% neighbours only. Read on demand (ba_gossip:values/1); nothing reacts to it.
gossip_topic(<<"rating">>) -> {rating,neighbour_promise,infinity,fun(V) -> true=valid(V),ok end};
gossip_topic(_) -> undefined.
gossip_event(_) -> ok.

%% Inputs: own delay (ms or none), the others' delays, the Response time (ms or none),
%% the worst timer lateness lately (ms), the gossip queue length.
rate(#{delay := Own,others := Others,response := Response,lag := Lag,queue := Queue}) ->
    #{delay => delay(Own,Others,Response),availability => availability(Lag,Queue)}.

delay(none,_,_) -> unknown;
delay(Own,_,Response) when is_number(Response),Own>Response -> slow;
delay(_,[],_) -> quick;
delay(Own,Others,_) ->
    Mean=lists:sum(Others)/length(Others),
    if Own=<1.5*Mean+100 -> quick;Own=<3*Mean+300 -> average;true -> slow end.

availability(Lag,Queue) ->
    if Lag<100,Queue<100 -> free;Lag<500,Queue<1000 -> working;true -> busy end.

%% The enums as sent: the position of each word. A Device that is not listening has no delay.
-spec wire(rating()) -> map().
wire(#{delay := Delay,availability := Availability}) ->
    Known=#{<<"availability">> => code(?AVAILABILITY,Availability)},
    case Delay of unknown -> Known;_ -> Known#{<<"delay">> => code(?DELAY,Delay)} end.

valid(#{<<"availability">> := A}=Wire) ->
    lists:all(fun(K) -> lists:member(K,[<<"availability">>,<<"delay">>]) end,maps:keys(Wire)) andalso
    is_integer(A) andalso A>=0 andalso A<length(?AVAILABILITY) andalso
    case maps:find(<<"delay">>,Wire) of
        {ok,D} -> is_integer(D) andalso D>=0 andalso D<length(?DELAY);
        error -> true
    end;
valid(_) -> false.

%% What the screen shows: each code as its word.
words(Wire) ->
    maps:from_list([word(K,V) || K := V <- Wire]).
word(<<"delay">>,V) -> {delay,lists:nth(V+1,?DELAY)};
word(<<"availability">>,V) -> {availability,lists:nth(V+1,?AVAILABILITY)}.

code(List,Word) -> length(lists:takewhile(fun(W) -> W=/=Word end,List)).

%% ---- The process -----------------------------------------------------------------
init([]) ->
    process_flag(priority,low),
    ba_published_state:open(ba_rating_state),
    {ok,tick(#{lags => [],due => undefined,sent => undefined})}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,#{lags := Lags,due := Due,sent := Sent}=S) ->
    Late=max(0,erlang:monotonic_time(millisecond)-Due),
    Recent=lists:sublist([Late|Lags],?HISTORY),
    Wire=wire(rate(inputs(Recent))),
    ba_published_state:publish(ba_rating_state,Wire),
    %% Neighbours hear it only when it changes.
    [ba_gossip:promise(<<"rating">>,Wire) || Wire=/=Sent],
    {noreply,tick(S#{lags := Recent,sent := Wire})};
handle_info(_,S) -> {noreply,S}.

tick(S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    S#{due := erlang:monotonic_time(millisecond)+?TICK_MS}.

inputs(Lags) ->
    View=ba_response_time:view(),
    {Pub,_}=ba_authentication:identity(),
    Self=binary:encode_hex(Pub),
    Reports=ba_response_time:delay_reports(),
    Own=case maps:find(Self,Reports) of {ok,#{reported_delay_ms := Ms}} -> Ms;error -> none end,
    %% The group is what the writer says the listeners add up to, else what other Devices flooded.
    Group=case maps:values(ba_gossip:values(<<"delays">>)) of
        [#{<<"mean">> := Mean}|_] -> [Mean];
        [] -> [D || {Device,#{reported_delay_ms := D}} <- maps:to_list(Reports),Device=/=Self]
    end,
    #{delay => Own,others => Group,
      response => case maps:get(ready,View,false) of true -> maps:get(offset_ms,View);false -> none end,
      lag => lists:max(Lags),
      queue => case ba_session_scope:whereis(ba_gossip) of
          undefined -> 0;
          Pid -> case process_info(Pid,message_queue_len) of {message_queue_len,N} -> N;undefined -> 0 end
      end}.
