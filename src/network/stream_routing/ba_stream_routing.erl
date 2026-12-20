%% Route selection and addressed stream control. The subscription owner
%% executes these transitions so there is one decision at a time for a feed.
-module(ba_stream_routing).
-export([wire/2,unwire/1,inputs/4,track/5,track/6,remove/2,observe/2,probe/1,reset/1,received_flow/4,received_observation/4,send/3]).

-export([check_stall/3,stall_reply/2]).
-ifdef(TEST).
-export([stall_decision/2]).
-endif.

-define(NS_PER_MS,1000000).
-define(MAX_SHARED_WAIT_MS,100).
-define(SHARED_DEADLINE_PERCENT,80).

%% Stream setup between two Devices names a stream by its source key and the
%% publication's incarnation: several publications can share one source key
%% (every Device's system audio is "default-output"), and one relay can serve
%% a listener more than one of them.
wire(Key,Inc) when is_binary(Key),is_binary(Inc) -> <<Key/binary,$@,Inc/binary>>.
unwire(Wire) ->
    Size=byte_size(Wire)-33,
    case Wire of
        <<Key:Size/binary,$@,Inc:32/binary>> when Size>0 -> {Key,Inc};
        _ -> {Wire,<<>>}
    end.

observe(Rows,S) -> update_feeds(fun(F,At) -> ba_audio_feed:observe(Rows,At,F) end,S).
probe(S) -> schedule_feed_probe(update_feeds(fun ba_audio_feed:probe/2,maps:remove(feed_probe,S))).
reset(S) -> maps:without([feeds,route_inputs],S).

%% A media worker owns one neighbour connection. SSRC groups the inputs for
%% the native receiver that authenticates and deduplicates their packets.
track(Worker,Ssrc,Conn,Target,S) -> track(Worker,Ssrc,Conn,Target,undefined,S).
track(Worker,Ssrc,Conn,Target,Held,S) ->
    Known=maps:get(route_inputs,S,#{}),
    Old=maps:get(Worker,Known,undefined),
    Next=S#{route_inputs => Known#{Worker => {Ssrc,Conn,Target,Held}}},
    refresh_tracks(lists:usort([Ssrc|case Old of {Previous,_,_,_} -> [Previous];_ -> [] end]),Next).

remove(Worker,S) ->
    case maps:take(Worker,maps:get(route_inputs,S,#{})) of
        {{Ssrc,_,_,_},Rest} -> refresh_tracks([Ssrc],S#{route_inputs => Rest});
        error -> S
    end.

%% Standby promotion, one decision per stalled primary. A disconnected
%% worker still takes the immediate remove/2 path. Packet repair continues
%% independently throughout these steps.
%%
%% 1. Check that the selected connection still has a standby. Ask for
%%    current primary progress on this Device without blocking other feeds.
check_stall(Engine,#{ssrc := Ssrc,conn := Conn,primary_progress_ns := _}=Event,S) ->
    Feed=maps:get({stream,Ssrc},maps:get(feeds,S,#{}),undefined),
    case {ba_session_scope:whereis(ba_audio_engine),Feed} of
        {Engine,#{mode := standby,primary := Conn,held := Held}}
                when is_pid(Engine),map_size(Held)>0,not is_map_key(retry,Feed) ->
            Checks=maps:get(stall_checks,S,gen_server:reqids_new()),
            Request=ba_audio_engine:send_command(Engine,#{op => primary_progress}),
            S#{stall_checks => gen_server:reqids_add(Request,{Engine,Event},Checks)};
        _ -> S
    end;
check_stall(_,_,S) -> S.

stall_reply(Message,#{stall_checks := Checks}=S) ->
    case gen_server:check_response(Message,Checks,true) of
        {Reply,{Engine,Event},Rest} ->
            Next=case gen_server:reqids_size(Rest) of
                0 -> maps:remove(stall_checks,S);
                _ -> S#{stall_checks := Rest}
            end,
            case {ba_session_scope:whereis(ba_audio_engine),Reply} of
                {Engine,{reply,{ok,Snapshot}}} ->
                    apply_decision(stall_decision(Event,Snapshot),Engine,Event,Next);
                _ -> Next
            end;
        _ -> S
    end.

%% 2. Discard a stale report if the primary advanced, changed or closed.
%%    A repair from a held connection cannot advance this timestamp.
stall_decision(#{ssrc := Ssrc,conn := Conn,primary_progress_ns := At},#{host_ns := Now,primaries := Rows}) ->
    case [Row || #{ssrc := I,conn := C,primary_progress_ns := T}=Row <- Rows,
                 I=:=Ssrc,C=:=Conn,T=:=At] of
        [] -> keep;
        [#{stall_after_ns := 0}] -> switch;  % untrained, already waited two seconds
        [#{stall_after_ns := Limit}] when Now-At<Limit -> keep;
        [#{stall_after_ns := Limit,delay_ms := Delay}] ->
            case shared_gap(Ssrc,At,Limit div 2,Rows) of
                false -> switch;
                true -> shared_decision(Now-At,Limit,Delay)
            end
    end.

%% 3. Another trained primary stopped within one recovery window.
%%    Recheck once after at most one more stall interval, capped at 100 ms
%%    extra and 80% of the playback budget. Measure from last progress so
%%    repeated reports cannot extend the deadline.
shared_gap(Ssrc,At,Window,Rows) ->
    lists:any(fun(#{ssrc := Other,primary_progress_ns := Last,stall_after_ns := Limit}) ->
        Other=/=Ssrc andalso Limit>0 andalso abs(At-Last)=<Window
    end,Rows).

shared_decision(Gap,Limit,DelayMs) ->
    Grace=min(Limit,?MAX_SHARED_WAIT_MS*?NS_PER_MS),
    Budget=DelayMs*?NS_PER_MS*?SHARED_DEADLINE_PERCENT div 100,
    Deadline=min(Limit+Grace,Budget),
    case Deadline-Gap of
        Remaining when Remaining>0 -> {wait,ceil(Remaining/?NS_PER_MS)};
        _ -> switch
    end.

%% 4. Only a confirmed stall changes the feed. Keep the connections open
%%    and tell the new primary to resume before holding the previous one.
apply_decision(keep,_,_,S) -> count_decision(kept,S);
apply_decision({wait,Ms},Engine,Event,S) ->
    erlang:send_after(Ms,self(),{recheck_stall,Engine,Event}),
    count_decision(deferred,S);
apply_decision(switch,_,#{ssrc := Ssrc,conn := Conn},S) ->
    Key={stream,Ssrc},Feeds=maps:get(feeds,S,#{}),
    case maps:find(Key,Feeds) of
        {ok,Feed} ->
            case ba_audio_feed:stalled(Conn,erlang:monotonic_time(millisecond),Feed) of
                {_,[]} -> S;
                {Next,Actions} ->
                    upstreams(Ssrc,Next),
                    send_feed_actions(Actions,Next),
                    count_decision(switched,S#{feeds := Feeds#{Key := Next}})
            end;
        error -> S
    end.

count_decision(Decision,S) ->
    Counts=maps:get(route_decisions,S,#{}),
    S#{route_decisions => maps:update_with(Decision,fun(N) -> N+1 end,1,Counts)}.

refresh_tracks(Ssrcs,S) ->
    lists:foldl(fun(Ssrc,Acc) ->
        Tracks=[{Conn,Target,Held} || {Stream,Conn,Target,Held} <-
            maps:values(maps:get(route_inputs,Acc)),Stream=:=Ssrc],
        Inputs=maps:from_list([{Conn,Target} || {Conn,Target,_} <- Tracks]),
        Feeds=maps:get(feeds,Acc,#{}), Key={stream,Ssrc},
        Feed=maps:get(Key,Feeds,ba_audio_feed:new(Ssrc)),
        Now=erlang:monotonic_time(millisecond),
        {Next,Actions}=case maps:get(mode,Feed,undefined)=:=standby orelse
                lists:any(fun({_,_,H}) -> is_boolean(H) end,Tracks) of
            true ->
                Held=maps:from_list([{Conn,Now} || {Conn,_,true} <- Tracks]),
                ba_audio_feed:standby_inputs(Inputs,Held,Now,Feed);
            false -> ba_audio_feed:inputs(Inputs,Now,Feed)
        end,
        upstreams(Ssrc,Next),
        send_feed_actions(Actions,Next),
        Updated=case map_size(Inputs) of 0 -> maps:remove(Key,Feeds);_ -> Feeds#{Key => Next} end,
        schedule_feed_probe(Acc#{feeds => Updated})
    end,S,Ssrcs).

%% Native recovery needs all inputs, but only the selected continuous
%% input can advance the stall clock during managed failover.
upstreams(_,#{inputs := Inputs}) when map_size(Inputs)=:=0 -> ok;
upstreams(Ssrc,#{inputs := Inputs}=Feed) ->
    Command=#{op => upstreams,ssrc => Ssrc,conns => maps:keys(Inputs)},
    Request=case Feed of
        #{mode := standby,primary := Conn} when is_integer(Conn) -> Command#{primary => Conn};
        _ -> Command
    end,
    case ba_session_scope:whereis(ba_audio_engine) of
        Engine when is_pid(Engine) -> _=ba_audio_engine:send_command(Engine,Request),ok;
        _ -> ok
    end.

received_flow(Peer,Key,#{<<"attempt">> := Attempt,<<"held">> := Held},Providers) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} -> gen_server:cast(Media,{flow,Held});
        _ -> ok
    end.

received_observation(Peer,Key,#{<<"attempt">> := Attempt,<<"observation">> := Observation},Providers) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} -> gen_server:cast(Media,{observation,Observation});
        _ -> ok
    end.

%% ---- Incoming feed selection ------------------------------------------------------
inputs({Origin,Key,Inc}=Publication,Ssrc,Inputs,S)
        when is_integer(Ssrc),Ssrc>=0,Ssrc=<16#ffffffff,is_map(Inputs),map_size(Inputs)=<32 ->
    Feeds=maps:get(feeds,S,#{}),
    Targets=[{Peer,Source} || {Peer,Source,_} <- maps:values(Inputs)],
    Valid=ba_hex:valid(Origin,64) andalso ba_hex:valid(Inc,32) andalso valid_source_key(Key)
        andalso (is_map_key(Publication,Feeds) orelse map_size(Feeds)<16)
        andalso length(lists:usort(Targets))=:=map_size(Inputs)
        andalso lists:all(fun valid_input/1,maps:to_list(Inputs)),
    case Valid of
        false -> error;
        true when map_size(Inputs)=:=0 -> {ok,S#{feeds => maps:remove(Publication,Feeds)}};
        true ->
            Feed=case maps:get(Publication,Feeds,undefined) of
                #{ssrc := Ssrc}=Existing -> Existing;
                _ -> ba_audio_feed:new(Ssrc)
            end,
            {Next,Actions}=ba_audio_feed:inputs(Inputs,erlang:monotonic_time(millisecond),Feed),
            send_feed_actions(Actions,Next),
            {ok,schedule_feed_probe(S#{feeds => Feeds#{Publication => Next}})}
    end;
inputs(_,_,_,_) -> error.

valid_input({Conn,{Peer,Key,Attempt}}) when is_integer(Conn),Conn>0,Conn=<16#ffffffff ->
    ba_hex:valid(Peer,64) andalso valid_source_key(Key) andalso ba_hex:valid(Attempt,32);
valid_input(_) -> false.
valid_source_key(Key) -> is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<161.

schedule_feed_probe(#{feeds := Feeds}=S) when map_size(Feeds)>0,not is_map_key(feed_probe,S) ->
    erlang:send_after(1000,self(),probe_feeds),S#{feed_probe => true};
schedule_feed_probe(S) -> S.

update_feeds(Update,#{feeds := Feeds}=S) ->
    Now=erlang:monotonic_time(millisecond),
    S#{feeds := maps:map(fun(_,Feed) ->
        {Next,Actions}=Update(Feed,Now),
        send_feed_actions(Actions,Next),Next
    end,Feeds)};
update_feeds(_,S) -> S.

send_feed_actions(Actions,#{mode := standby}) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        send(Peer,<<"flow:",Key/binary>>,fun() -> ba_stream_format:flow(Attempt,Action=:=hold) end)
    end,Actions);
send_feed_actions(Actions,_) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        Observation=case Action of hold -> <<"duplicate">>;resume -> <<"needed">> end,
        send(Peer,<<"observation:",Key/binary>>,fun() -> ba_stream_format:observation(Attempt,Observation) end)
    end,Actions).

%% A stream setup message to one Device: the value sent, or undefined when it
%% cannot be built (an endpoint without usable candidates): logged, and the
%% attempt times out.
send(Peer,Topic,Value) ->
    try V=Value(),ba_gossip:direct(Peer,Topic,V),V
    catch _:Why -> logger:warning("Stream setup ~ts not sent: ~p",[Topic,Why]),undefined end.

