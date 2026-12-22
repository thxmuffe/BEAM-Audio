%% Standing requests (DESIGN section 4, open points 4, 10 and 11). A Device answers a Watch until its
%% lease ends and keeps nothing else; an asker renews its Watch while somebody keeps asking.
%% The graph Watch: every Device reports its graph each interval, and the asker keeps the newest
%% report of each where anybody can read it. The delay Watch: the Automatic writer asks, each
%% listener's delay goes up the neighbour the request came through, merged with what is below it
%% (ba_fold), and the writer is told what arrives. This module does not know what a delay means.
-module(ba_watch).
-behaviour(gen_server).
-export([start_link/0,valid/1,watched/3,answer/4,ask/3,rows/1]).
-export([watched_delays/2,want_delays/0,report/2,folded/2,forget_peer/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([offset/3,send_up/1,drop_stale/1]).
-endif.
-define(MIN_MS,5000).
-define(MAX_MS,60000).
-define(LEASE_MS,60000).
-define(TICK_MS,1000).
-define(DELAY_LEASE_MS,60000).
-define(ASKERS,4).
-define(WITHIN_MS,2000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

valid(#{<<"interval_ms">> := I,<<"expires_ms">> := End}=V)
        when map_size(V)=:=2,is_integer(I),I>0,is_integer(End),End>0 -> ok.

watched(Asker,Id,Value) -> cast({watched,Asker,Id,Value}).
answer(Author,Id,N,Value) -> cast({answer,Author,Id,N,Value}).
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

%% Ask for reports for Lease ms more. The same Id comes back while a Watch of that interval runs.
ask(Interval,Lease,Session) -> gen_server:call(ba_session_scope:ref(?MODULE),{ask,Interval,Lease,Session}).

%% The Automatic writer wants delay summaries: asking goes on while this is
%% called, and the caller gets each that arrives as {folded, Child, Summary}.
want_delays() -> cast({want_delays,self()}).
%% A neighbour's request for them arrived; Parent is the neighbour it first came through.
watched_delays(Writer,Parent) -> cast({watched_delays,Writer,Parent}).
%% This Device's own batch of delays: up the Watch's neighbour when there is one, flooded when not.
report(Count,Sum) -> cast({report,Count,Sum}).
%% A neighbour's summary of the listeners below it; a neighbour's path closed.
folded(Child,Summary) -> cast({folded,Child,Summary}).
forget_peer(Peer) -> cast({forget_peer,Peer}).

%% What the Devices have reported for Id so far, [{Device,Report,AgeMs}]; the owner is not called.
rows(Id) ->
    case ba_session_scope:table(?MODULE) of
        undefined -> [];
        Table -> Now=erlang:monotonic_time(millisecond),
                 [{Device,Report,Now-At} || [Device,Report,At] <- ets:match(Table,{{Id,'$1'},'$2','$3'})]
    end.

init([]) ->
    Table=ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Public,_}=ba_authentication:identity(),
    erlang:send_after(?TICK_MS,self(),tick),
    {ok,#{table => Table,self => binary:encode_hex(Public),held => #{},asking => #{},blocks => #{},
          watch => undefined,children => #{},share => undefined,dirty => false,wanted => undefined}}.

%% ---- A Device holding a Watch ----
handle_cast({watched,Asker,Id,#{<<"interval_ms">> := Interval,<<"expires_ms">> := Until}},
            #{self := Self,held := Held}=S) ->
    Key={Asker,Id},Now=erlang:system_time(millisecond),
    Open=[K || {K,#{until := U}} <- maps:to_list(Held),U>Now],
    case lists:member(Key,Open) orelse length(Open)<?ASKERS of
        true ->
            Every=min(max(Interval,?MIN_MS),?MAX_MS),
            %% A Watch still in Held has its timer running; its answers carry the new lease.
            [erlang:send_after(offset(Self,Every,Now),self(),{report,Key}) || not is_map_key(Key,Held)],
            {noreply,S#{held := Held#{Key => #{until => Until,interval => Every}}}};
        false -> {noreply,S}
    end;
%% ---- An asker receiving the blocks of a report ----
handle_cast({answer,Author,Id,N,#{<<"data">> := Data,<<"more">> := More}},
            #{table := Table,asking := Asking,blocks := Blocks}=S) when is_map_key(Id,Asking) ->
    Now=erlang:monotonic_time(millisecond),Key={Id,Author},
    {First,Seen}=case maps:find(Key,Blocks) of
        {ok,{F,Held}} when Now-F=<?WITHIN_MS -> {F,Held};
        _ -> {Now,#{}}
    end,
    Block=Seen#{N => {Data,More}},
    case ba_quiescence:complete_report(Block,Author,maps:get(session,maps:get(Id,Asking))) of
        {ok,Report} -> ets:insert(Table,{Key,Report,Now}),{noreply,S#{blocks := maps:remove(Key,Blocks)}};
        _ -> {noreply,S#{blocks := Blocks#{Key => {First,Block}}}}
    end;
%% ---- The delay Watch ----
handle_cast({want_delays,Writer},#{wanted := Wanted}=S) ->
    {noreply,S#{writer => Writer,wanted := renew(<<"watch_delay">>,true,Wanted,mono(),?DELAY_LEASE_MS)}};
handle_cast({watched_delays,Writer,Parent},#{self := Self}=S) when Writer=/=Self ->
    {noreply,S#{watch := #{writer => Writer,parent => Parent,until => mono()+?DELAY_LEASE_MS,granted => may_ask(Writer)}}};
handle_cast({watched_delays,_,_},S) -> {noreply,S};
handle_cast({report,Count,Sum},S) ->
    case parent(S) of
        undefined -> ba_gossip:observe(session,<<"response">>,#{<<"count">> => Count,<<"sum_ns">> => Sum}),{noreply,S};
        _ -> {noreply,send_up(S#{share := ba_fold:batch(Count,Sum,erlang:system_time(millisecond)),dirty := true})}
    end;
%% The writer reads it as it reads listeners; any other Device only passes it on.
handle_cast({folded,Child,Summary},#{children := Children}=S) ->
    [Writer ! {folded,Child,Summary} || Writer <- [maps:get(writer,S,undefined)],is_pid(Writer)],
    {noreply,S#{children := Children#{Child => Summary},dirty := true}};
handle_cast({forget_peer,Peer},#{watch := Watch,children := Children}=S) ->
    {noreply,S#{watch := case Watch of #{parent := Peer} -> undefined;_ -> Watch end,children := maps:remove(Peer,Children)}};
handle_cast(_,S) -> {noreply,S}.

handle_call({ask,Interval,Lease,Session},_,#{asking := Asking}=S) ->
    Now=erlang:system_time(millisecond),
    Every=min(max(Interval,?MIN_MS),?MAX_MS),
    Id=case [K || {K,#{interval := I}} <- maps:to_list(Asking),I=:=Every] of
        [Same|_] -> Same;
        [] -> binary:encode_hex(crypto:strong_rand_bytes(16))
    end,
    #{published := Published}=Entry=maps:get(Id,Asking,#{interval => Every,session => Session,published => undefined}),
    Granted=min(?LEASE_MS,Lease),
    Next=renew(<<"watch_graph:",Id/binary>>,#{<<"interval_ms">> => Every,<<"expires_ms">> => Now+Granted},Published,Now,Granted),
    {reply,Id,S#{asking := Asking#{Id => Entry#{published := Next}}}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_info({report,{Asker,Id}=Key},#{held := Held}=S) ->
    case maps:find(Key,Held) of
        {ok,#{until := Until,interval := Interval}} ->
            case erlang:system_time(millisecond)<Until of
                true ->
                    ba_quiescence:request(Asker,Id,monitor_graph,Until),
                    erlang:send_after(Interval,self(),{report,Key}),{noreply,S};
                false -> {noreply,S#{held := maps:remove(Key,Held)}}
            end;
        error -> {noreply,S}
    end;
%% Once a second: nothing is kept after a lease, and what changed goes up.
handle_info(tick,S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    {noreply,send_up(drop_stale(confirm(sweep(S))))};
handle_info(_,S) -> {noreply,S}.

%% Each Device reports at its own point of the interval, so the asker gets a steady stream, not a burst.
offset(Self,Interval,Now) -> (erlang:phash2(Self,Interval)-(Now rem Interval)+Interval) rem Interval.

%% A Watch is renewed when half the lease granted is gone, and only while asking goes on.
renew(Topic,Value,Published,Now,Granted) ->
    case Published=:=undefined orelse Published-Now<Granted div 2 of
        true -> ba_gossip:promise(Topic,Value),Now+Granted;
        false -> Published
    end.

%% Watches that lapsed lose their rows, and blocks that never completed go.
sweep(#{table := Table,asking := Asking,blocks := Blocks}=S) ->
    Now=erlang:system_time(millisecond),Mono=erlang:monotonic_time(millisecond),
    Lapsed=[Id || {Id,#{published := P}} <- maps:to_list(Asking),P<Now],
    [ets:match_delete(Table,{{Id,'_'},'_','_'}) || Id <- Lapsed],
    S#{asking := maps:without(Lapsed,Asking),
       blocks := maps:filter(fun({Id,_},{First,_}) -> Mono-First=<?WITHIN_MS andalso not lists:member(Id,Lapsed) end,Blocks)}.

%% A delay Watch is answered only while its author may set the Response time, a right that may reach this Device after it.
confirm(#{watch := #{writer := Writer}=Watch}=S) -> S#{watch := Watch#{granted := may_ask(Writer)}};
confirm(S) -> S.
may_ask(Device) -> ba_response_setting:may_set(maps:get(Device,ba_session:published_privileges(),[])).

parent(#{watch := #{parent := Parent,until := Until,granted := true}}) -> case Until>mono() of true -> Parent;false -> undefined end;
parent(_) -> undefined.

drop_stale(#{children := Children,share := Share}=S) ->
    Now=erlang:system_time(millisecond),
    Kept=maps:filter(fun(_,Part) -> ba_fold:fresh(Now,Part) end,Children),
    Own=case Share=/=undefined andalso ba_fold:fresh(Now,Share) of true -> Share;false -> undefined end,
    S#{children := Kept,share := Own,dirty := maps:get(dirty,S) orelse map_size(Kept)=/=map_size(Children) orelse Own=/=Share}.

send_up(#{dirty := true,share := Share,children := Children}=S) ->
    case {parent(S),[Part || Part <- [Share|maps:values(Children)],Part=/=undefined]} of
        {undefined,_} -> S;
        {_,[]} -> S#{dirty := false};
        {Parent,Parts} -> ba_gossip:fold(Parent,ba_fold:up(ba_fold:merge(Parts))),S#{dirty := false}
    end;
send_up(S) -> S.

mono() -> erlang:monotonic_time(millisecond).
