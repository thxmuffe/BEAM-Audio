%% Routing decides which connections each stream has, and asks
%% ba_stream_builder to make the changes. It finds where a stream can be fed
%% through neighbours: a listener seeks the publication (`seek:`) a few hops
%% out; a Device that has it, or can reach it, answers with a feed and the path
%% the audio takes (`feed:`). Paths never include the asking Device. From the
%% Devices that confirmed a feed it chooses a playing connection and a held
%% standby, defers a Device that refused or timed out, retries later and
%% promotes the standby when the playing connection fails. It also decides
%% when a subscription that lost its stream opens again. Its functions take
%% the stream host's state and return it.
-module(ba_stream_routing).
-export([inputs/4,track/5,track/6,remove/2,observe/2,probe/1,reset/1,received_flow/4,received_observation/4]).

-export([check_stall/3,stall_reply/2,verify_switch/4]).
-ifdef(TEST).
-export([stall_decision/2]).
-endif.

-export([sought/4,fed/4,send_due_seeks/2,refresh_feed_paths/1,searched/3,
         sync_neighbours/1,restores/1,restore_one/2,restore_due/2,retry_due/3,
         refused/5,connection_down/4,standby_down/4,standby_opened/4,set_fresh/3]).
-ifdef(TEST).
-export([source_path/2,prune_inputs/5,prioritize/3,after_exit/4,local_source/5]).
-endif.

-define(NS_PER_MS,1000000).
-define(MAX_SHARED_WAIT_MS,100).
%% A route switched to should deliver within a round trip.
-define(VERIFY_MS,300).
-define(SILENT_MS,200).
-define(SHARED_DEADLINE_PERCENT,80).
%% How often a standby may be traded for the same local neighbour.
-define(LOCAL_RETRY_MS,30000).

observe(Rows,S) -> update_feeds(fun(F,At) -> ba_stream_route:observe(Rows,At,F) end,S).
probe(S) -> schedule_feed_probe(update_feeds(fun probe_route/2,maps:remove(feed_probe,S))).
probe_route(Feed,Now) ->
    case ba_stream_route:probe(Feed,Now) of
        {Ready,[]} -> ba_stream_route:prefer(Ready,Now,fun(Peer) -> preference(swarm_peer_metrics:get(Peer)) end);
        Result -> Result
    end.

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
    case {ba_stream_payload:engine(),Feed} of
        {Engine,#{mode := standby,primary := Conn,held := Held}}
                when is_pid(Engine),map_size(Held)>0,not is_map_key(retry,Feed) ->
            ba_stream_history:event(check_stall,native_stall,#{ssrc => Ssrc,conn => Conn,standbys => map_size(Held)}),
            Checks=maps:get(stall_checks,S,gen_server:reqids_new()),
            Request=ba_stream_payload:primary_progress(Engine),
            S#{stall_checks => gen_server:reqids_add(Request,{Engine,Event},Checks)};
        {Engine,#{primary := Conn}=Current} when is_pid(Engine) ->
            Why=case maps:is_key(retry,Current) of true -> resume_pending;false -> no_standby end,
            ba_stream_history:event(keep,Why,#{ssrc => Ssrc,conn => Conn}),S;
        _ -> S
    end;
check_stall(_,_,S) -> S.

stall_reply(Message,#{stall_checks := Checks}=S) ->
    case gen_server:check_response(Message,Checks,true) of
        {Reply,{verify,Engine,Ssrc,Conn},Rest} ->
            verified(Reply,Engine,Ssrc,Conn,checked(Rest,S));
        {Reply,{Engine,Event},Rest} ->
            Next=checked(Rest,S),
            case {ba_stream_payload:engine(),Reply} of
                {Engine,{reply,{ok,Snapshot}}} ->
                    {Decision,Why,Values}=evaluate_stall(Event,Snapshot),
                    Details=maps:merge(maps:with([ssrc,conn],Event),Values),
                    case Decision of
                        {wait,Ms} -> ba_stream_history:event(wait,Why,Details#{wait_ms => Ms});
                        _ -> ba_stream_history:event(Decision,Why,Details)
                    end,
                    apply_decision(Decision,Engine,Event,Next);
                _ -> ba_stream_history:event(keep,progress_unavailable,maps:with([ssrc,conn],Event)),Next
            end;
        _ -> S
    end.

checked(Rest,S) ->
    case gen_server:reqids_size(Rest) of
        0 -> maps:remove(stall_checks,S);
        _ -> S#{stall_checks := Rest}
    end.

%% 2. Discard a stale report if the primary advanced, changed or closed.
%%    A repair from a held connection cannot advance this timestamp.
-ifdef(TEST).
stall_decision(Event,Snapshot) -> element(1,evaluate_stall(Event,Snapshot)).
-endif.

evaluate_stall(#{ssrc := Ssrc,conn := Conn,primary_progress_ns := At},#{host_ns := Now,primaries := Rows}) ->
    Gap=Now-At,
    case [Row || #{ssrc := I,conn := C,primary_progress_ns := T}=Row <- Rows,
                 I=:=Ssrc,C=:=Conn,T=:=At] of
        [] -> {keep,stale_stall,#{gap_ns => Gap}};
        [#{stall_after_ns := 0}=Primary] ->
            {switch,untrained_timeout,(maps:with([silence_limit_ns],Primary))#{gap_ns => Gap}};
        [#{stall_after_ns := Limit}] when Gap<Limit ->
            {keep,below_threshold,#{gap_ns => Gap,stall_after_ns => Limit}};
        [#{stall_after_ns := Limit,delay_ms := Delay}] ->
            Values=#{gap_ns => Gap,stall_after_ns => Limit,delay_ms => Delay,shared_window_ns => Limit div 2},
            case shared_gap(Ssrc,At,Limit div 2,Rows) of
                false -> {switch,isolated_stall,Values};
                {Other,Distance} -> shared_decision(Gap,Limit,Delay,Values#{other_ssrc => Other,distance_ns => Distance})
            end
    end.

%% 3. Another trained primary stopped within one recovery window.
%%    Recheck once after at most one more stall interval, capped at 100 ms
%%    extra and 80% of the playback budget. Measure from last progress so
%%    repeated reports cannot extend the deadline.
shared_gap(Ssrc,At,Window,Rows) ->
    case [{Other,abs(At-Last)} || #{ssrc := Other,primary_progress_ns := Last,stall_after_ns := Limit} <- Rows,
              Other=/=Ssrc,Limit>0,abs(At-Last)=<Window] of
        [] -> false;
        [Match|_] -> Match
    end.

shared_decision(Gap,Limit,DelayMs,Values) ->
    Grace=min(Limit,?MAX_SHARED_WAIT_MS*?NS_PER_MS),
    Budget=DelayMs*?NS_PER_MS*?SHARED_DEADLINE_PERCENT div 100,
    Deadline=min(Limit+Grace,Budget),
    Evidence=Values#{deadline_ns => Deadline,grace_ns => Grace,budget_percent => ?SHARED_DEADLINE_PERCENT,
                     max_grace_ms => ?MAX_SHARED_WAIT_MS},
    case Deadline-Gap of
        Remaining when Remaining>0 -> {{wait,ceil(Remaining/?NS_PER_MS)},shared_gap,Evidence};
        _ -> {switch,shared_deadline,Evidence}
    end.

%% 4. Only a confirmed stall changes the feed. Keep the connections open
%%    and tell the new primary to resume before holding the previous one.
apply_decision(keep,_,_,S) -> count_decision(kept,S);
apply_decision({wait,Ms},Engine,Event,S) ->
    erlang:send_after(Ms,self(),{recheck_stall,Engine,Event}),
    count_decision(deferred,S);
apply_decision(switch,Engine,#{ssrc := Ssrc,conn := Conn},S) ->
    Key={stream,Ssrc},Feeds=maps:get(feeds,S,#{}),
    case maps:find(Key,Feeds) of
        {ok,Feed} ->
            case ba_stream_route:stalled(Conn,now_ms(),Feed) of
                {_,[]} -> ba_stream_history:event(keep,route_changed,#{ssrc => Ssrc,conn => Conn}),S;
                {Next,Actions} ->
                    ba_stream_history:event(promote,confirmed_stall,#{ssrc => Ssrc,conn => Conn,
                        next_conn => maps:get(primary,Next)}),
                    flag_provider(Conn,Feed),
                    upstreams(Ssrc,Next),
                    send_feed_actions(Actions,Next),
                    verify_later(Engine,Ssrc,maps:get(primary,Next)),
                    count_decision(switched,S#{feeds := Feeds#{Key := Next}})
            end;
        error -> S
    end.

flag_provider(Conn,#{inputs := Inputs}) ->
    case Inputs of #{Conn := {Peer,_,_}} -> flag(Peer);_ -> ok end.
%% What came from this neighbour failed: diagnostics looks closer, here and there.
flag(Peer) ->
    swarm_published_state:notify(ba_stream_trouble,swarm_sticky_labels:attach(needs_attention,Peer)).

%% 5. A switch recovers only if the new route delivers. Silence there too
%%    means both providers are gone: replace one now, instead of swapping
%%    between them until a connection is declared lost.
verify_later(Engine,Ssrc,Conn) ->
    erlang:send_after(?VERIFY_MS,self(),{verify_switch,Engine,Ssrc,Conn}).

verify_switch(Engine,Ssrc,Conn,S) ->
    case {ba_stream_payload:engine(),maps:get({stream,Ssrc},maps:get(feeds,S,#{}),undefined)} of
        {Engine,#{mode := standby,primary := Conn}} when is_pid(Engine) ->
            Checks=maps:get(stall_checks,S,gen_server:reqids_new()),
            Request=ba_stream_payload:primary_progress(Engine),
            S#{stall_checks => gen_server:reqids_add(Request,{verify,Engine,Ssrc,Conn},Checks)};
        _ -> S
    end.

verified({reply,{ok,#{host_ns := Now,primaries := Rows}}},Engine,Ssrc,Conn,S) ->
    Silent=[At || #{ssrc := I,conn := C,primary_progress_ns := At} <- Rows,I=:=Ssrc,C=:=Conn,
                  Now-At>=?SILENT_MS*?NS_PER_MS],
    case {Silent,ba_stream_payload:engine()} of
        {[_|_],Engine} -> replace_silent(Ssrc,Conn,S);
        _ -> S
    end;
verified(_,_,_,_,S) -> S.

%% Drop the silent standby and ask every other neighbour afresh. Earlier
%% confirmations may come from Devices that are just as stuck; only one that
%% answers now can be picked.
replace_silent(Ssrc,Conn,#{subscriptions := Subs}=S) ->
    Key={stream,Ssrc},
    case maps:get(Key,maps:get(feeds,S,#{}),undefined) of
        #{primary := Conn,inputs := #{Conn := {Peer,_,_}}=Inputs,held := Held}=Feed when map_size(Held)>0 ->
            [Old|_]=maps:keys(Held),
            {OldPeer,_,Attempt}=maps:get(Old,Inputs),
            Records=maps:to_list(Subs)++[{Id,R} || {{Id,_},R} <- maps:to_list(maps:get(standbys,S,#{}))],
            case [{Id,R} || {Id,#{attempt := A}=R} <- Records,A=:=Attempt] of
                [{Id,#{intent := #{device := Origin,source_key := Source},incarnation := Inc}}|_] ->
                    Pub={Origin,Source,Inc},
                    ba_stream_history:event(starved,both_silent,#{ssrc => Ssrc,conn => Conn,peer => Peer}),
                    [flag(Silent) || Silent <- [Peer,OldPeer]],
                    Deferred=defer_peer(Id,OldPeer,silent,defer_peer(Id,Peer,silent,S)),
                    #{feeds := Feeds}=Deferred,
                    Forgotten=Deferred#{feeds := Feeds#{Key := ba_stream_route:starved(Feed)},
                        confirmed_feeds => maps:remove(Pub,maps:get(confirmed_feeds,Deferred,#{}))},
                    [send_seek({Pub,Other,swarm_hex:random(16),0,make_ref()})
                     || Other <- neighbours()--[Peer,OldPeer]],
                    drop_provider(Id,OldPeer,silent,Forgotten);
                [] -> S
            end;
        _ -> S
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
        Feed=maps:get(Key,Feeds,ba_stream_route:new(Ssrc)),
        Now=now_ms(),
        {Next,Actions}=case maps:get(mode,Feed,undefined)=:=standby orelse
                lists:any(fun({_,_,H}) -> is_boolean(H) end,Tracks) of
            true ->
                Held=maps:from_list([{Conn,Now} || {Conn,_,true} <- Tracks]),
                ba_stream_route:standby_inputs(Inputs,Held,Now,Feed);
            false -> ba_stream_route:inputs(Inputs,Now,Feed)
        end,
        case {maps:get(primary,Feed),maps:get(primary,Next)} of
            {Same,Same} -> ok;
            {Old,New} ->
                Reason=case {Old,New} of {undefined,_} -> first_input;{_,undefined} -> no_input;_ -> input_removed end,
                ba_stream_history:event(select_primary,Reason,#{ssrc => Ssrc,conn => Old,next_conn => New,
                    available => map_size(Inputs)})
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
    Command=#{ssrc => Ssrc,conns => maps:keys(Inputs)},
    Request=case Feed of
        #{mode := standby,primary := Conn} when is_integer(Conn) -> Command#{primary => Conn};
        _ -> Command
    end,
    case ba_stream_payload:engine() of
        Engine when is_pid(Engine) -> _=ba_stream_payload:upstreams(Engine,Request),ok;
        _ -> ok
    end.

received_flow(Peer,Key,#{<<"attempt">> := Attempt,<<"held">> := Held},Providers) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} ->
            ba_stream_history:event(flow_received,remote_request,#{peer => Peer,attempt => Attempt,held => Held}),
            gen_server:cast(Media,{flow,Held});
        _ -> ok
    end.

received_observation(Peer,Key,#{<<"attempt">> := Attempt,<<"observation">> := Observation},Providers) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} -> gen_server:cast(Media,{observation,ba_stream_format:observation_kind(Observation)});
        _ -> ok
    end.

%% ---- Incoming feed selection ------------------------------------------------------
inputs({Origin,Key,Inc}=Publication,Ssrc,Inputs,S)
        when is_integer(Ssrc),Ssrc>=0,Ssrc=<16#ffffffff,is_map(Inputs),map_size(Inputs)=<32 ->
    Feeds=maps:get(feeds,S,#{}),
    Targets=[{Peer,Source} || {Peer,Source,_} <- maps:values(Inputs)],
    Valid=swarm_hex:valid(Origin,64) andalso swarm_hex:valid(Inc,32) andalso valid_source_key(Key)
        andalso (is_map_key(Publication,Feeds) orelse map_size(Feeds)<16)
        andalso length(lists:usort(Targets))=:=map_size(Inputs)
        andalso lists:all(fun valid_input/1,maps:to_list(Inputs)),
    case Valid of
        false -> error;
        true when map_size(Inputs)=:=0 -> {ok,S#{feeds => maps:remove(Publication,Feeds)}};
        true ->
            Feed=case maps:get(Publication,Feeds,undefined) of
                #{ssrc := Ssrc}=Existing -> Existing;
                _ -> ba_stream_route:new(Ssrc)
            end,
            {Next,Actions}=ba_stream_route:inputs(Inputs,now_ms(),Feed),
            send_feed_actions(Actions,Next),
            {ok,schedule_feed_probe(S#{feeds => Feeds#{Publication => Next}})}
    end;
inputs(_,_,_,_) -> error.

valid_input({Conn,{Peer,Key,Attempt}}) when is_integer(Conn),Conn>0,Conn=<16#ffffffff ->
    swarm_hex:valid(Peer,64) andalso valid_source_key(Key) andalso swarm_hex:valid(Attempt,32);
valid_input(_) -> false.
valid_source_key(Key) -> is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<161.

schedule_feed_probe(#{feeds := Feeds}=S) when map_size(Feeds)>0,not is_map_key(feed_probe,S) ->
    erlang:send_after(1000,self(),probe_feeds),S#{feed_probe => true};
schedule_feed_probe(S) -> S.

update_feeds(Update,#{feeds := Feeds}=S) ->
    Now=now_ms(),
    S#{feeds := maps:map(fun(_,Feed) ->
        {Next,Actions}=Update(Feed,Now),
        case {Feed,Next} of
            {#{mode := standby,primary := Old},#{primary := New,ssrc := Ssrc}} when Old=/=New ->
                ba_stream_history:event(promote,preferred_provider,#{ssrc => Ssrc,conn => Old,next_conn => New}),
                upstreams(Ssrc,Next);
            _ -> ok
        end,
        send_feed_actions(Actions,Next),Next
    end,Feeds)};
update_feeds(_,S) -> S.

send_feed_actions(Actions,#{mode := standby,ssrc := Ssrc}) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        ba_stream_history:event(flow_request,Action,#{peer => Peer,attempt => Attempt,ssrc => Ssrc}),
        ba_stream_gossip:send(Peer,<<"flow:",Key/binary>>,fun() -> ba_stream_format:flow(Attempt,Action=:=hold) end)
    end,Actions);
send_feed_actions(Actions,#{ssrc := Ssrc}) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        ba_stream_history:event(optimizer_request,Action,#{peer => Peer,attempt => Attempt,ssrc => Ssrc}),
        Observation=case Action of hold -> duplicate;resume -> needed end,
        ba_stream_gossip:send(Peer,<<"observation:",Key/binary>>,fun() -> ba_stream_format:observation(Attempt,Observation) end)
    end,Actions).

%% Discovery, selection and recovery
-define(UPSTREAM_LIMIT,2).
-define(REFUSED_MS,10000).  % ask full or timed-out Devices last for this long

neighbours() ->
    case membership() of {ok,#{neighbours := Ns}} -> Ns;_ -> [] end.
membership() -> try swarm_membership:current() catch exit:_ -> {error,unavailable} end.
now_ms() -> erlang:monotonic_time(millisecond).

%% ---- Feeds: seek and feed through neighbours ---------------------------------

sought(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"search">> := Search,<<"depth">> := Depth},S) ->
    {Key,_}=ba_stream_format:unwire(Wire),
    Pub={Origin,Key,Inc},
    HasContract=maps:is_key({publish,Peer,Key},maps:get(contracts,S,#{})),
    case swarm_load:busy() of
        true ->
            [send_feed(Peer,Pub,Search,[]) || HasContract],S;
        false -> seek_feed(Peer,Pub,Search,Depth,HasContract,S)
    end.

seek_feed(Peer,{_,Key,Inc}=Pub,Search,Depth,HasContract,S) ->
    HasCap=ba_stream_builder:has_capacity(S),
    case {ba_stream_builder:provider_source(Key,Inc,S),HasContract,HasCap} of
        {{ok,_},true,true} ->
            notify_seekers(Pub,add_seeker(Pub,Peer,Search,S));
        {_,true,true} ->
            send_feed(Peer,Pub,Search,[]),
            S1=add_seeker(Pub,Peer,Search,S),
            forward_seek(Peer,Pub,Search,Depth,S1);
        _ ->
            forward_seek(Peer,Pub,Search,Depth,S)
    end.

forward_seek(From,{Origin,_,_}=Pub,Search,Depth,S) ->
    D=maps:get(discovery,S,#{}),
    S#{discovery => swarm_route_search:forward(Pub,Search,Depth,From,Origin,neighbours(),now_ms(),D)}.

fed(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"status">> := Status}=V,S) ->
    {Key,_}=ba_stream_format:unwire(Wire),
    Pub={Origin,Key,Inc},
    Path=maps:get(<<"path">>,V,[Origin || Peer=:=Origin]),
    Paths=maps:get(peer_paths,S,#{}),
    Known=maps:get(Pub,Paths,#{}),
    Confirmed=maps:get(confirmed_feeds,S,#{}),List=maps:get(Pub,Confirmed,[]),
    Result=ba_stream_format:feed_status(Status),
    Usable=Result=:=confirmed andalso swarm_route_search:valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)),
    FeedReason=case {Result,Usable} of {confirmed,false} -> invalid_path;_ -> Result end,
    ba_stream_history:event(feed_received,FeedReason,#{peer => Peer,origin => Origin,incarnation => Inc,usable => Usable,
        hops => length(Path),search => maps:get(<<"search">>,V,undefined)}),
    Peers=case Usable of true -> List++[Peer || not lists:member(Peer,List)];false -> lists:delete(Peer,List) end,
    Updated=case Peers of [] -> maps:remove(Pub,Confirmed);_ -> Confirmed#{Pub => Peers} end,
    S#{peer_paths => Paths#{Pub => Known#{Peer => Path}},confirmed_feeds => Updated}.

source_path({Origin,Key,Inc}=Pub,S) ->
    Self=maps:get(self_id,S,Origin),
    case maps:get(Key,maps:get(sources,S,#{}),undefined) of
        #{offer := #{incarnation := Inc}} when Self=:=Origin -> [Origin];
        _ ->
            Paths=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
            %% Advertise the selected route immediately on promotion. A
            %% delayed native source event must not restore the old path.
            Primary=fun(Ssrc) ->
                case maps:get({stream,Ssrc},maps:get(feeds,S,#{}),undefined) of
                    #{mode := standby,primary := Selected} -> Selected;
                    _ -> maps:get(Ssrc,maps:get(active_inputs,S,#{}),undefined)
                end
            end,
            Fresh=[P || #{media := P,fresh := true,state := active,incarnation := I,
                intent := #{device := O,source_key := K}} <- maps:values(maps:get(subscriptions,S,#{}))++
                    maps:values(maps:get(standbys,S,#{})),I=:=Inc,O=:=Origin,K=:=Key],
            Candidates=[Path++[Self] || {Worker,{Ssrc,Conn,{Peer,K,_},_}} <- maps:to_list(maps:get(route_inputs,S,#{})),
                K=:=ba_stream_format:wire(Key,Inc),lists:member(Worker,Fresh),Primary(Ssrc)=:=Conn,
                Path <- [maps:get(Peer,Paths,[])],swarm_route_search:valid_path(Origin,Peer,Path,Self),length(Path)<8],
            case Candidates of [First|_] -> First;[] -> [] end
    end.

subscription_publications(Subs) ->
    [{O,K,I} || #{intent := #{device := O,source_key := K},incarnation := I} <- maps:values(Subs)].

refresh_feed_paths(#{self_id := Self,subscriptions := Subs,sources := Sources}=S) ->
    Pubs=lists:usort(subscription_publications(Subs)++
                    [{Self,K,I} || {K,#{offer := #{incarnation := I}}} <- maps:to_list(Sources)]),
    Current=maps:from_list([{Pub,source_path(Pub,S)} || Pub <- Pubs]),
    Old=maps:get(local_paths,S,#{}),
    Changed=[{Pub,Path} || {Pub,Path} <- maps:to_list(Current),maps:get(Pub,Old,[]) =/= Path],
    lists:foldl(fun({{_,Key,Inc}=Pub,Path},Acc) ->
        [send_feed(Peer,Pub,swarm_hex:random(16),Path) || {{Peer,K},#{listen := #{<<"incarnation">> := I}}} <-
            maps:to_list(maps:get(providers,Acc,#{})),K=:=ba_stream_format:wire(Key,Inc),I=:=Inc],
        notify_seekers(Pub,Path,Acc)
    end,S#{local_paths => Current},Changed);
refresh_feed_paths(S) -> S.

send_feed(Peer,{Origin,Key,Inc},Search,Path) ->
    Status=case can_feed(Peer,Path) of true -> confirmed;false -> capacity end,
    ba_stream_gossip:send(Peer,<<"feed:",(ba_stream_format:wire(Key,Inc))/binary>>,
        fun() -> ba_stream_format:feed(Origin,Inc,Search,Status,Path) end).

can_feed(Peer,Path) -> Path=/=[] andalso not lists:member(Peer,Path).

origin_first(Origin,Peers) ->
    case lists:member(Origin,Peers) of true -> [Origin|lists:delete(Origin,Peers)];false -> Peers end.

ensure_search({Origin,_,_}=Pub,Neighbours,S) ->
    Peers=origin_first(Origin,Neighbours),
    S#{discovery => swarm_route_search:ensure(Pub,Peers,now_ms(),maps:get(discovery,S,#{}))}.

send_due_seeks(#{discovery := D,subscriptions := Subs}=S,Now) ->
    Live=maps:from_keys(subscription_publications(Subs),true),
    {Sends,Next}=swarm_route_search:due(Live,neighbours(),Now,D),
    lists:foreach(fun send_seek/1,Sends),
    S#{discovery := Next};
send_due_seeks(S,_) -> S.

send_seek({{Origin,Key,Inc}=Pub,Peer,Search,Depth,Ref}) ->
    ba_stream_history:event(seek,find_feed,(swarm_route_search:limits())#{
        peer => Peer,origin => Origin,incarnation => Inc,search => Search,depth => Depth}),
    swarm_gossip:direct(Peer,<<"seek:",(ba_stream_format:wire(Key,Inc))/binary>>,
                        ba_stream_format:seek(Origin,Inc,Search,Depth),{Pub,Ref}).

confirmed_for({Origin,_,_}=Pub,Peers,S) ->
    List=[P || P <- maps:get(Pub,maps:get(confirmed_feeds,S,#{}),[]),lists:member(P,Peers),ba_stream_route:path_usable(Pub,P,S)],
    origin_first(Origin,List).

prune_confirmed(Peers,S) ->
    Confirmed=maps:get(confirmed_feeds,S,#{}),
    S#{confirmed_feeds => maps:map(fun(_,List) -> [P || P <- List,lists:member(P,Peers)] end,Confirmed)}.

add_seeker(Pub,Peer,Search,S) ->
    Seekers=maps:get(pending_seekers,S,#{}),
    Current=maps:get(Pub,Seekers,#{}),
    case map_size(Current)<32 orelse is_map_key(Peer,Current) of
        true -> S#{pending_seekers => Seekers#{Pub => Current#{Peer => Search}}};
        false -> S
    end.

notify_seekers(Pub,S) -> notify_seekers(Pub,source_path(Pub,S),S).
notify_seekers(Pub,Path,S) ->
    Seekers=maps:get(pending_seekers,S,#{}),
    Waiting=maps:get(Pub,Seekers,#{}),
    Available=case swarm_load:busy() of true -> [];false -> Path end,
    Remaining=maps:filter(fun(Peer,Search) ->
        case can_feed(Peer,Path) of
            true -> send_feed(Peer,Pub,Search,Available),false;
            false -> true
        end
    end,Waiting),
    Updated=case map_size(Remaining) of 0 -> maps:remove(Pub,Seekers);_ -> Seekers#{Pub => Remaining} end,
    S#{pending_seekers => Updated}.

%% ---- Connections of each subscription ----------------------------------------
%% Each subscription has a playing connection and up to ?UPSTREAM_LIMIT-1 held
%% standbys, each from a neighbour that confirmed a feed whose path does not
%% pass through this Device.

sync_neighbours(#{suspended := true}=S) -> S;
sync_neighbours(#{subscriptions := Subs}=S) when map_size(Subs)=:=0 -> S;
sync_neighbours(#{subscriptions := Subs}=S) ->
    case membership() of
        {ok,#{neighbours := Peers}} ->
            Pruned=prune_confirmed(Peers,S),
            lists:foldl(fun({Id,#{state := State,incarnation := Inc,descriptor := _,intent := #{device := Origin,source_key := Key}}=R},Acc)
                    when State=:=active;State=:=opening;State=:=searching ->
                Pub={Origin,Key,Inc},
                Next=prune_inputs(Id,R,Pub,Peers,Acc),
                Current=maps:get(Id,maps:get(subscriptions,Next)),
                case maps:is_key(incarnation,Current) of
                    true -> fill_paths(Id,Current,Pub,Peers,Next);
                    false -> Next
                end;
               (_,Acc) -> Acc
            end,Pruned,maps:to_list(Subs));
        _ -> S
    end.

%% Promotion changes which connection carries audio, not which worker
%% owns the subscription. Validate both slots, removing invalid alternates
%% first so a replacement cannot route the stream back through this Device.
prune_inputs(Id,R,Pub,Peers,S) ->
    Usable=fun(P) -> lists:member(P,Peers) andalso ba_stream_route:path_usable(Pub,P,S) end,
    Prune=fun(P,R0) ->
        Why=case lists:member(P,Peers) of true -> invalid_path;false -> neighbour_lost end,
        ba_stream_history:path(prune,Why,R0,#{peer => P})
    end,
    Paths=maps:filter(fun
        ({Sub,P},Path) when Sub=:=Id ->
            case Usable(P) of
                true -> true;
                false -> Prune(P,Path),ba_stream_builder:withdraw(Path),ba_stream_builder:close_receiver({path,Id,P},Path),false
            end;
        (_,_) -> true
    end,maps:get(standbys,S,#{})),
    Next=S#{standbys => Paths},
    case is_pid(maps:get(media,R,undefined)) andalso not Usable(ba_stream_builder:upstream(R)) of
        false -> Next;
        true -> close_primary(Id,R,Prune,Next)
    end.

drop_provider(Id,Peer,Why,#{subscriptions := Subs}=S) ->
    Note=fun(P,R) -> ba_stream_history:path(drop,Why,R,#{peer => P}) end,
    case maps:take({Id,Peer},maps:get(standbys,S,#{})) of
        {Path,Paths} ->
            Note(Peer,Path),ba_stream_builder:withdraw(Path),
            ba_stream_builder:close_receiver({path,Id,Peer},Path),
            S#{standbys => Paths};
        error ->
            #{Id := R}=Subs,
            case is_pid(maps:get(media,R,undefined)) andalso ba_stream_builder:upstream(R)=:=Peer of
                true -> close_primary(Id,R,Note,S);
                false -> S
            end
    end.

close_primary(Id,R,Note,S) ->
    Note(ba_stream_builder:upstream(R),R),
    ba_stream_builder:withdraw(R),
    Closed=ba_stream_builder:put_sub(Id,ba_stream_builder:close_receiver(Id,R),S),
    promote_alternate(Id,Closed).

fill_paths(Id,R,Pub,Peers,S) ->
    Paths=maps:get(standbys,S,#{}),
    Standbys=[Peer || {Sub,Peer} <- maps:keys(Paths),Sub=:=Id],
    HasPrimary=is_pid(maps:get(media,R,undefined)),
    Connected=case HasPrimary of true -> [ba_stream_builder:upstream(R)|Standbys];false -> Standbys end,
    Confirmed=confirmed_for(Pub,Peers,S),
    Retry=maps:get(path_retry,S,#{}),
    Available=[Peer || Peer <- Confirmed--Connected,not maps:is_key({Id,Peer},Retry)],
    Candidates=prioritize(Id,Available,S),
    Missing=?UPSTREAM_LIMIT-length(Connected),
    Rank=fun(P) -> preference(swarm_peer_metrics:get(P)) end,
    Wanting=HasPrimary andalso not lists:any(fun(P) -> Rank(P)=:=0 end,Connected),
    ToSeek=case length(Candidates)<Missing of
        true -> Peers--Confirmed--Connected;
        %% Both places are taken, neither from this network: ask who is in it.
        false -> [P || Wanting,P <- Peers--Confirmed--Connected,Rank(P)=:=0]
    end,
    Next=ensure_search(Pub,ToSeek,S),
    case {HasPrimary,maps:get(state,R),Missing,Candidates} of
        {false,_,_,[Primary|_]} ->
            ba_stream_history:path(select,first_available,R,#{peer => Primary,candidates => length(Candidates),
                connected => length(Connected),limit => ?UPSTREAM_LIMIT}),
            ba_stream_builder:open_primary(Id,R#{upstream => Primary},Next);
        {true,active,N,[Standby|_]} when N>0 ->
            ba_stream_history:path(select,fill_standby,maps:remove(attempt,R),#{peer => Standby,candidates => length(Candidates),
                connected => length(Connected),limit => ?UPSTREAM_LIMIT}),
            case ba_stream_builder:open_path(Id,Standby,R,Next) of
                {ok,Opening} -> Opening;
                error -> retry_path(Id,Standby,Next)
            end;
        {true,active,0,_} -> try_local(Id,R,Pub,Standbys,Candidates,Rank,Next);
        _ -> Next
    end.

%% Trade the standby for a neighbour in this network. The playing connection
%% stays until that one has been seen to deliver (ba_stream_route:prefer).
try_local(Id,R,{Origin,_,_},[Standby],Candidates,Rank,#{self_id := Self}=S) ->
    Now=now_ms(),
    Tried=maps:filter(fun(_,Until) -> Until>Now end,maps:get(local_tried,S,#{})),
    Connected=[ba_stream_builder:upstream(R),Standby],
    case local_source(Self,Origin,Connected,[P || P <- Candidates,not is_map_key({Id,P},Tried)],Rank) of
        none -> S;
        Peer ->
            ba_stream_history:path(select,local_neighbour,maps:remove(attempt,R),#{peer => Peer,replaces => Standby}),
            Dropped=drop_provider(Id,Standby,local_neighbour,S#{local_tried => Tried#{{Id,Peer} => Now+?LOCAL_RETRY_MS}}),
            case ba_stream_builder:open_path(Id,Peer,R,Dropped) of
                {ok,Opening} -> Opening;
                error -> retry_path(Id,Peer,Dropped)
            end
    end;
try_local(_,_,_,_,_,_,S) -> S.

%% The neighbour to take over from, when nothing connected is in this network.
%% Of two that have no local source only the higher ID takes from the lower, so
%% that they cannot take from each other. The publisher itself always will do.
local_source(Self,Origin,Connected,Candidates,Rank) ->
    case lists:any(fun(P) -> Rank(P)=:=0 end,Connected) of
        true -> none;
        false ->
            case [P || P <- Candidates,Rank(P)=:=0,P=:=Origin orelse P<Self] of
                [Peer|_] -> Peer;
                [] -> none
            end
    end.
%% ---- What the builder reported ----------------------------------------------
%% A neighbour refused this Device's `listen:` (ba_stream_builder:answered/4
%% already closed that connection): ask it last for a while, retry it later,
%% and a refused playing connection hands over to a standby.
refused(Id,Peer,Reason,Role,S) when Role=:=standby;Role=:=playing ->
    Next=retry_path(Id,Peer,refused_by(Id,Peer,Reason,S)),
    case Role of standby -> Next;playing -> promote_alternate(Id,Next) end.

promote_alternate(Id,S) ->
    case alternate_path(Id,S) of
        {Peer,Path} -> promote_path(Id,Peer,Path,S);
        none -> S
    end.

%% A standby's worker stopped.
standby_down(Id,Peer,Reason,S) ->
    Paths=maps:get(standbys,S,#{}),
    Path=maps:get({Id,Peer},Paths,#{}),
    ba_stream_history:path(standby_down,swarm_diagnostics:reason(Reason),Path,#{peer => Peer}),
    Remaining=maps:remove({Id,Peer},Paths),
    retry_path(Id,Peer,after_exit(Id,Peer,Reason,S#{standbys => Remaining})).

%% The playing connection's worker stopped: a standby takes over if there is
%% one; otherwise the subscription waits to open again.
connection_down(Id,R,Reason,S) ->
    Failure = swarm_diagnostics:reason(Reason),
    ba_stream_history:path(primary_down,Failure,R,#{}),
    Upstream=ba_stream_builder:upstream(R),
    Available=after_exit(Id,Upstream,Reason,S),
    Closed=ba_stream_builder:closed(Id,R),
    case {Failure,alternate_path(Id,S)} of
        {_,{Peer,Path}} ->
            Retrying=retry_path(Id,Upstream,Available),
            promote_path(Id,Peer,Path,ba_stream_builder:put_sub(Id,Closed,Retrying));
        {normal,_} -> ba_stream_builder:put_sub(Id,Closed,S);
        %% The stream stopped without the publisher closing it.
        _ ->
            ba_stream_builder:kept(R,false),
            ba_stream_builder:put_sub(Id,Closed#{error => Failure},swarm_diagnostics:count(Failure,Available))
    end.

%% A standby opened: it becomes the playing connection if the subscription
%% has none playing yet.
standby_opened(Id,Peer,R,S) ->
    ba_stream_history:path(standby_open,transport_ready,R,#{}),
    ba_stream_builder:kept(R,true),
    Open=ba_stream_builder:start_playback(R#{state := active,fresh => false}),
    promote_path(Id,Peer,Open,S).

%% A Device that refused may be asked again.
retry_due(Id,Peer,S) ->
    S#{path_retry => maps:remove({Id,Peer},maps:get(path_retry,S,#{}))}.

searched(Token,At,#{discovery := D}=S) ->
    S#{discovery := swarm_route_search:processed(Token,At,D)};
searched(_,_,S) -> S.

%% ---- Opening a subscription again -------------------------------------------
%% Subscriptions due to open again do, once the clock is ready.
restore_due(Now,S) ->
    Due=[Id || {Id,At} <- restores(S),At=<Now],
    case Due=/=[] andalso clock_ready(S) of
        true -> lists:foldl(fun restore_one/2,S,Due);
        false -> S
    end.

restores(#{suspended := true}) -> [];
restores(#{subscriptions := Items}=S) ->
    [{Id,At} || {Id,#{retry_at := At}=R} <- maps:to_list(Items),restore_offer(R,S)=/=error].

restore_offer(#{media := undefined,state := State,intent := #{device := Peer,source_key := Key}},
              #{suspended := false,offers := Offers,contracts := Contracts})
        when State=/=opening,State=/=searching ->
    case maps:is_key({subscribe,Peer,Key},Contracts) of
        true -> maps:find({Peer,Key},Offers);
        false -> error
    end;
restore_offer(_,_) -> error.

restore_one(Id,#{subscriptions := Items}=S) ->
    #{intent := #{session := Session,source_key := Key}}=R=maps:get(Id,Items),
    case restore_offer(R,S) of
        {ok,#{incarnation := Inc,paused := Paused,profiles := #{channel := D}}} ->
            case membership() of
                {ok,#{session := Session}} ->
                    case ba_stream_builder:backend_missing(D) of
                        true -> ba_stream_builder:put_sub(Id,R#{state := waiting_for_backend,error => ba_stream_builder:missing_backend_reason(D),retry_at := now_ms()+1000},S);
                        false -> open(Id,R#{source => Key,incarnation => Inc,descriptor => D,source_paused => Paused,attempt => swarm_hex:random(16)},S)
                    end;
                _ -> S
            end;
        error -> S
    end.
%% Ask even a directly reachable source to confirm that its provider is ready.
open(Id,#{intent := #{device := Origin,source_key := Key},incarnation := Inc}=R,S) ->
    case membership() of
        {ok,#{neighbours := [_|_]=Peers}} ->
            Searching=R#{state := searching,media := undefined},
            fill_paths(Id,Searching,{Origin,Key,Inc},Peers,ba_stream_builder:put_sub(Id,Searching,S));
        _ -> ba_stream_builder:put_sub(Id,R#{retry_at := now_ms()+1000},S)
    end.

%% Prefer another confirmed route after a refusal or setup timeout.
%% Keep the failed peer eligible when it is the only choice.
prioritize(Id,Peers,S) ->
    Now=now_ms(),Deferred=maps:get(refused,S,#{}),
    Rows=[swarm_peer_metrics:get(P) || P <- Peers],
    Key=fun(#{peer := P}=Row) -> {maps:get({Id,P},Deferred,Now)>Now,preference(Row)} end,
    [P || #{peer := P} <- swarm_topology:rank(Rows,Key)].

preference(Row) ->
    case swarm_topology:defer(Row) of
        true -> 2;
        false -> case swarm_topology:local(Row) of true -> 0;false -> 1 end
    end.

after_exit(Id,Peer,engine_setup_timeout,S) -> defer_peer(Id,Peer,engine_setup_timeout,S);
after_exit(_,_,_,S) -> S.

refused_by(Id,Peer,capacity,S) -> defer_peer(Id,Peer,capacity,S);
refused_by(_,_,_,S) -> S.

defer_peer(Id,Peer,Reason,S) ->
    Now=now_ms(),
    ba_stream_history:event(defer_peer,Reason,#{peer => Peer,subscription => Id,defer_ms => ?REFUSED_MS}),
    Live=maps:filter(fun(_,Until) -> Until>Now end,maps:get(refused,S,#{})),
    S#{refused => Live#{{Id,Peer} => Now+?REFUSED_MS}}.

retry_path(Id,Peer,S) ->
    Retry=maps:get(path_retry,S,#{}),
    case maps:is_key({Id,Peer},Retry) of
        true -> S;
        false ->
            RetryMs=1000,
            ba_stream_history:event(retry,path_unavailable,#{subscription => Id,peer => Peer,retry_ms => RetryMs}),
            erlang:send_after(RetryMs,self(),{retry_standby,Id,Peer}),
            S#{path_retry => Retry#{{Id,Peer} => true}}
    end.
clock_ready(S) ->
    Module = swarm_settings:app(audio_clock_adapter,swarm_clock),
    try ba_subscription:clock_ready(Module:status(),maps:get(resume_after,S)) catch _:_ -> false end.
alternate_path(Id,S) ->
    Paths=[{Peer,R} || {{Sub,Peer},R} <- maps:to_list(maps:get(standbys,S,#{})),Sub=:=Id],
    case [Path || {_,#{state := active}}=Path <- Paths] of
        [Active|_] -> Active;
        [] -> case Paths of [First|_] -> First;[] -> none end
    end.
%% A usable neighbour may arrive before the first attempted path.
promote_path(Id,Peer,R,#{subscriptions := Subs}=S) ->
    case maps:get(Id,Subs) of
        #{state := active} -> ba_stream_builder:put_sub({path,Id,Peer},R,S);
        Primary ->
            ba_stream_history:path(promote_path,no_active_primary,R,#{peer => Peer}),
            Paths0=maps:remove({Id,Peer},maps:get(standbys,S,#{})),
            Paths=case maps:get(media,Primary,undefined) of
                P when is_pid(P) -> Paths0#{{Id,ba_stream_builder:upstream(Primary)} => Primary};
                _ -> Paths0
            end,
            Current=R#{intent := maps:get(intent,Primary)},
            Selected=case maps:get(state,Current) of active -> ba_stream_builder:start_playback(Current);_ -> Current end,
            ba_stream_builder:put_sub(Id,Selected,S#{standbys => Paths})
    end.

%% ---- Freshness ----------------------------------------------------------------------
%% A connection's audio became fresh or stale. Fresh audio can feed others:
%% waiting seekers hear about it and waiting listeners are admitted.
set_fresh(Pid,Fresh,S) ->
    {NextSubs,Hit1}=mark_fresh(Pid,Fresh,maps:get(subscriptions,S)),
    {NextPaths,Hit2}=mark_fresh(Pid,Fresh,maps:get(standbys,S,#{})),
    S1=S#{subscriptions := NextSubs,standbys => NextPaths},
    case Fresh of
        true ->
            S2=lists:foldl(fun notify_seekers/2,S1,Hit1++Hit2),
            ba_stream_builder:admit_pending(S2);
        %% Freshness belongs to the whole SSRC, including repairs. Only
        %% input_stalled identifies which connection needs replacement.
        false -> S1
    end.

mark_fresh(Pid,Fresh,Map) ->
    maps:fold(fun(K,#{media := P,intent := #{device := Origin,source_key := Key},incarnation := Inc}=R,{Acc,Hits}) when P=:=Pid ->
            {Acc#{K => R#{fresh => Fresh}},[{Origin,Key,Inc}|Hits]};
        (_,_,Acc) -> Acc
    end,{Map,[]},Map).
