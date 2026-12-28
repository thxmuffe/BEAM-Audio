%% The delay Watch (DESIGN section 4, open point 10): the Automatic writer asks, each listener's
%% delay goes up the neighbour the request came through, merged with what is below it (swarm_fold),
%% and the writer is told what arrives. This module does not know what a delay means. It serves
%% the Response time, so it is on that lane and not on the graph's (swarm_watch).
-module(swarm_delay_watch).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([gossip_topic/1,gossip_event/1]).
-export([start_link/0,want_delays/0,report/2,folded/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([send_up/1,drop_stale/1]).
-endif.
-define(TICK_MS,1000).
-define(DELAY_LEASE_MS,60000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% The Automatic writer asks for delay summaries: each renewal is news.
gossip_topic(<<"watch_delay">>) -> {watch_delay,watch,?DELAY_LEASE_MS,fun(true) -> ok end};
gossip_topic(_) -> undefined.

%% It is answered up the neighbour it first came through.
gossip_event({delivered,#{author := Writer,topic := <<"watch_delay">>,from := Parent}}) -> cast({watched_delays,Writer,Parent});
gossip_event({path_closed,Peer}) -> cast({forget_peer,Peer});
gossip_event(_) -> ok.

%% The Automatic writer wants delay summaries: asking goes on while this is
%% called, and the caller gets each that arrives as {folded, Child, Summary}.
want_delays() -> cast({want_delays,self()}).
%% This Device's own batch of delays: up the Watch's neighbour when there is one, flooded when not.
report(Count,Sum) -> cast({report,Count,Sum}).
%% A neighbour's summary of the listeners below it.
folded(Child,Summary) -> cast({folded,Child,Summary}).

cast(Message) -> gen_server:cast(swarm_session_scope:ref(?MODULE),Message).

init([]) ->
    erlang:send_after(?TICK_MS,self(),tick),
    {ok,#{self => swarm_authentication:device_id(),watch => undefined,children => #{},share => undefined,dirty => false,wanted => undefined}}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({want_delays,Writer},#{wanted := Wanted}=S) ->
    {noreply,S#{writer => Writer,wanted := swarm_watch:renew(<<"watch_delay">>,true,Wanted,mono(),?DELAY_LEASE_MS)}};
handle_cast({watched_delays,Writer,Parent},#{self := Self}=S) when Writer=/=Self ->
    {noreply,S#{watch := #{writer => Writer,parent => Parent,until => mono()+?DELAY_LEASE_MS,granted => may_ask(Writer)}}};
handle_cast({watched_delays,_,_},S) -> {noreply,S};
handle_cast({report,Count,Sum},S) ->
    case parent(S) of
        undefined -> swarm_gossip:observe(session,<<"response">>,#{<<"count">> => Count,<<"sum_ns">> => Sum}),{noreply,S};
        _ -> {noreply,send_up(S#{share := swarm_fold:batch(Count,Sum,erlang:system_time(millisecond)),dirty := true})}
    end;
%% The writer reads it as it reads listeners; any other Device only passes it on.
handle_cast({folded,Child,Summary},#{children := Children}=S) ->
    [Writer ! {folded,Child,Summary} || Writer <- [maps:get(writer,S,undefined)],is_pid(Writer)],
    {noreply,S#{children := Children#{Child => Summary},dirty := true}};
handle_cast({forget_peer,Peer},#{watch := Watch,children := Children}=S) ->
    {noreply,S#{watch := case Watch of #{parent := Peer} -> undefined;_ -> Watch end,children := maps:remove(Peer,Children)}};
handle_cast(_,S) -> {noreply,S}.

%% Once a second what changed goes up.
handle_info(tick,S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    {noreply,send_up(drop_stale(confirm(S)))};
handle_info(_,S) -> {noreply,S}.

%% A delay Watch is answered only while its author may set the Response time, a right that may reach this Device after it.
confirm(#{watch := #{writer := Writer}=Watch}=S) -> S#{watch := Watch#{granted := may_ask(Writer)}};
confirm(S) -> S.
may_ask(Device) -> swarm_response_setting:may_set(maps:get(Device,swarm_session:published_privileges(),[])).

parent(#{watch := #{parent := Parent,until := Until,granted := true}}) -> case Until>mono() of true -> Parent;false -> undefined end;
parent(_) -> undefined.

drop_stale(#{children := Children,share := Share}=S) ->
    Now=erlang:system_time(millisecond),
    Kept=maps:filter(fun(_,Part) -> swarm_fold:fresh(Now,Part) end,Children),
    Own=case Share=/=undefined andalso swarm_fold:fresh(Now,Share) of true -> Share;false -> undefined end,
    S#{children := Kept,share := Own,dirty := maps:get(dirty,S) orelse map_size(Kept)=/=map_size(Children) orelse Own=/=Share}.

send_up(#{dirty := true,share := Share,children := Children}=S) ->
    case {parent(S),[Part || Part <- [Share|maps:values(Children)],Part=/=undefined]} of
        {undefined,_} -> S;
        {_,[]} -> S#{dirty := false};
        {Parent,Parts} -> swarm_gossip:fold(Parent,swarm_fold:up(swarm_fold:merge(Parts))),S#{dirty := false}
    end;
send_up(S) -> S.

mono() -> erlang:monotonic_time(millisecond).
