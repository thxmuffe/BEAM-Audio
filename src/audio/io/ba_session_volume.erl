%% The Session's volume: where a Device on air last set its volume knob. One
%% for everyone: with several Devices on air the latest change stands, and
%% every stream and calibration's sweeps play at it. Audio is always sent as
%% it is. The knob also travels in each stream's reports, so the engine follows
%% a change at once; the record settles which one stands.
-module(ba_session_volume).
-behaviour(gen_server).
-behaviour(ba_gossip_owners).
-export([start_link/0,current/0]).
-export([gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([heard/4]).
-endif.
%% After going on air, time for the others' records to arrive first.
-define(SETTLE_MS,5000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% {Device that set it, percent}; none while that Device is off air.
-spec current() -> {binary(),0..100} | none.
current() ->
    case [{R,A,V} || #{revision := R,author := A,value := V} <- ba_gossip:records(<<"session_volume">>)] of
        [] -> none;
        Records ->
            {_,Author,V}=lists:max(Records),
            Standing=case ba_session:published_status() of
                #{id := Author} -> knob()=:=V;
                _ -> ba_stream_host:broadcast_announced([Author])
            end,
            case Standing of true -> {Author,V};false -> none end
    end.

%% This Device's knob while it is on air, in percent. Only a broadcast's
%% capture names it, not a microphone's.
knob() ->
    case [V || #{volume := V} <- ba_published_state:get(ba_audio_connection_stats,[audio,captures],[]),is_number(V)] of
        [V|_] -> round(100*V);
        [] -> none
    end.

gossip_topic(<<"session_volume">>) ->
    {session_volume,promise,infinity,fun(V) when is_integer(V),V>=0,V=<100 -> ok end};
gossip_topic(_) -> undefined.
gossip_event({delivered,_}) -> gen_server:cast(ba_session_scope:ref(?MODULE),changed);
gossip_event(_) -> ok.

init([]) ->
    self() ! look,
    {ok,#{knob => off_air,sent => none}}.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(changed,S) -> {noreply,mix(S)};
handle_cast(_,S) -> {noreply,S}.
%% The engine's readings are published about once a second, without a message.
handle_info(look,#{knob := Was}=S) ->
    erlang:send_after(1000,self(),look),
    Knob=knob(),
    {Say,Next}=heard(Knob,erlang:monotonic_time(millisecond),fun() -> current()=/=none end,Was),
    [ba_gossip:promise(<<"session_volume">>,Knob) || Say],
    {noreply,mix(S#{knob := Next})};
handle_info(_,S) -> {noreply,S}.

%% Whether to tell the Session this knob: when it moves on air, and otherwise
%% only while no Device on air has set the volume. State: off_air, or since
%% when on air and the knob last seen.
heard(none,_,_,_) -> {false,off_air};
heard(Knob,Now,_,off_air) -> {false,{Now,Knob}};
heard(Knob,_,_,{Since,Seen}) when Knob=/=Seen -> {true,{Since,Knob}};
heard(_,Now,_,{Since,_}=S) when Now-Since<?SETTLE_MS -> {false,S};
heard(_,_,Standing,S) -> {not Standing(),S}.

%% Tells the engine once per change. The Device that set the volume hears every
%% stream through that knob already.
mix(#{sent := Sent}=S) ->
    V=case {current(),ba_session:published_status()} of
        {{Self,_},#{id := Self}} -> 1.0;
        {{_,Percent},_} -> Percent/100;
        {none,_} -> -1.0
    end,
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> S#{sent := none};
        Engine when Sent=:={Engine,V} -> S;
        Engine -> gen_server:cast(Engine,{session_volume,V}),S#{sent := {Engine,V}}
    end.
