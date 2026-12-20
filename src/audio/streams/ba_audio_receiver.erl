%% Owns independent durable subscriptions and local publication permissions.
%% Media is the native engine only: this process receives publications and routes subscription
%% and stream-setup control; audio never passes through it.
%%
%% Stream setup is a direct exchange between the two Devices, never gossip
%% (ba_gossip:direct/3; ba_stream_format): the listener sends `listen:<source>`
%% to the publisher (its attempt and engine endpoint), the publisher answers
%% `stream:<source>` (the attempt it answers, the wrapped stream key and its
%% endpoint, or why it refused or closed). Nothing repairs a lost message, so
%% the listener sends its endpoint again every ?RESEND_MS until answered, and
%% the publisher answers a repeated endpoint with its same answer. A new
%% attempt is a new ICE connection; the same attempt may add ICE candidates or
%% restart ICE with new credentials. Liveness belongs to the media path: an
%% attempt ends when its ICE checks fail or its worker stops, and a publication
%% that is not kept lapses (ba_gossip).
-module(ba_audio_receiver).
-behaviour(gen_server).
-export([start_link/0,on_air_offers/1,published_snapshot/0,published_connections/0,published_measurements/0,diagnostic_snapshot/0,subscribe/3,stop/0,stop/1,
         playback/2,set_contract/5,clear_contract/3,register_source/1,
         suspend/0,resume/0,broadcast_incarnation/0,keep_output/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-ifdef(TEST).
-export([prune_inputs/5,source_path/2,prioritize/3,after_exit/4]).
-endif.
-define(RESEND_MS,1000).
-define(BLOCKED_RETRY_MS,250).
-define(SEARCH_FANOUT,4).
-define(MAX_SEARCH_DEPTH,4).
-define(MAX_SEEN_SEARCHES,256).
-define(SEARCH_RETRY_MS,2000).
-define(SEEK_INTERVAL_MS,500).
-define(UPSTREAM_LIMIT,2).
-define(REFUSED_MS,10000).  % ask full or timed-out providers last for this long
-define(MEASUREMENT_HISTORY,16).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
%% The Devices this one hears on air: unpaused offers of the Session's broadcast.
on_air_offers(Audio) ->
    lists:usort([D || #{source_key := <<"default-output">>,paused := false,device := D} <- maps:get(offers,Audio,[])]).

published_snapshot() ->
    ba_published_state:get(ba_audio_receiver_state,[view],#{}).

%% Topology reads never wait behind a worker's native engine commands.
published_connections() ->
    maps:values(ba_published_state:get(ba_audio_receiver_state,[connections],#{})).

%% Recent measurements, newest first, e.g. speaker_start_ms: time from the
%% first start_speaker attempt to an open speaker. Graph nodes carry these.
published_measurements() ->
    ba_published_state:get(ba_audio_receiver_state,[measurements],#{}).

%% Explicit diagnostics sample workers from the requesting process. The
%% receiver remains free to handle negotiation and hardware control.
diagnostic_snapshot() ->
    case ba_published_state:read(ba_audio_receiver_state) of
        {ok,#{value := #{view := View,workers := Workers}}} ->
            Requests=maps:fold(fun(Key,Pid,Acc) -> gen_server:send_request(Pid,status,Key,Acc) end,
                               gen_server:reqids_new(),Workers),
            Status=read_transports(Requests,{abs,now_ms()+100},#{}),
            Subs=maps:map(fun(Id,Row) -> Row#{transport => maps:get({subscription,Id},Status,#{})} end,
                          maps:get(subscriptions,View)),
            Providers=[Row#{transport => maps:get({provider,{Peer,Source}},Status,#{})} ||
                        #{peer := Peer,source := Source}=Row <- maps:get(provider_status,View)],
            View#{subscriptions := Subs,provider_status := Providers};
        unknown -> #{}
    end.

read_transports(Requests,Deadline,Acc) ->
    case gen_server:receive_response(Requests,Deadline,true) of
        {{reply,Status},Key,Rest} -> read_transports(Rest,Deadline,Acc#{Key => Status});
        {{error,_},Key,Rest} -> read_transports(Rest,Deadline,Acc#{Key => #{error => unavailable}});
        _ -> Acc
    end.
subscribe(Peer,Source,Profile) -> call({subscribe,Peer,Source,Profile}).
stop() -> call(stop).
stop(Id) -> call({stop,Id}).
playback(Id,Action) -> call({playback,Id,Action}).
set_contract(Direction,Peer,Source,Id,Revision) -> call({contract,Direction,Peer,Source,Id,Revision}).
clear_contract(Direction,Peer,Source) -> call({clear_contract,Direction,Peer,Source}).
register_source(Pid) -> call({register,Pid}).
suspend() -> call(suspend).
resume() -> call(resume).
broadcast_incarnation() ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> undefined;
        Pid -> gen_server:call(Pid,broadcast_incarnation)
    end.
%% The speaker is on in a live Session: keep the output open between streams.
keep_output(Keep) when is_boolean(Keep) ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid,{keep_output,Keep})
    end.
call(Request) ->
    case ba_audio_sup:ensure_started() of ok -> gen_server:call(ba_session_scope:ref(?MODULE),Request,10000);Error -> Error end.
init([]) ->
    %% At a Session's orderly end its sources stop first: their 'DOWN' messages
    %% are handled before the supervisor's stop, so each is promised off air.
    %% A crash promises nothing; on restart the saved settings decide again.
    process_flag(trap_exit,true),
    Items = ba_subscription:load(),
    %% A restarted receiver can have missed publications already in gossip.
    gen_server:cast(ba_session_scope:ref(ba_gossip),audio_publications),
    _=ba_published_state:open(ba_audio_receiver_state),
    {ok,publish(queue(#{self_id => local_id(),sources => #{},offers => #{},subscriptions => maps:map(fun(_,I) -> waiting(I) end,Items),
          providers => #{},publications => #{},lapses => #{},contracts => #{},
          suspended => false,resume_after => undefined,rejected => 0,publishing => true}))}.
waiting(I) -> #{intent => I,state => waiting_for_source,media => undefined,retry_at => now_ms()}.
handle_call(Request,From,S) ->
    {reply,Reply,Next}=on_call(Request,From,S),
    {reply,Reply,changed(S,Next)}.

handle_info(reconcile,S) ->
    {noreply,reconcile_published(S#{queued => false})};
handle_info({timeout,Ref,work},#{timer := {Ref,_}}=S) ->
    {noreply,reconcile_published(S#{timer := undefined})};
handle_info(Message,S) ->
    {noreply,Next}=on_info(Message,S),
    {noreply,changed(S,Next)}.

%% Fold bursts of control changes together, outside the call that changed them.
queue(#{queued := true}=S) -> S;
queue(S) -> self() ! reconcile,S#{queued => true}.

changed(S,Next0) ->
    Next=refresh_feed_paths(Next0),
    %% Publish before waking automation: its first read must see this change.
    [publish(Next) || S=/=Next],
    notify(S,Next),
    Keys=[offers,subscriptions,contracts,sources,suspended,lapses,audio_paths,confirmed_feeds,peer_paths],
    case maps:with(Keys,S)=:=maps:with(Keys,Next) of
        true -> Next;
        false -> queue(Next)
    end.

notify(S,S) -> ok;
notify(#{offers := Offers,sources := Sources,subscriptions := Subs},
       #{offers := Offers,sources := Sources,subscriptions := Subs}) -> ok;
notify(S,Next) ->
    case automation_view(S)=:=automation_view(Next) of
        true -> ok;
        false -> ba_session_device_handler:audio_input_changed()
    end.

%% Ignore retries, transport counters and timing: report only what automation uses.
automation_view(#{offers := Offers,sources := Sources,subscriptions := Subs}) ->
    {maps:keys(Sources),maps:keys(Offers),
     maps:map(fun(_,R) -> maps:with([intent,state,error,mix_ready],R) end,Subs)}.

on_call(broadcast_incarnation,_,S) ->
    {reply,active_broadcast(S),S};
on_call({input_routes,Publication,Ssrc,Inputs},_,S) ->
    case ba_stream_routing:inputs(Publication,Ssrc,Inputs,S) of
        {ok,Next} -> {reply,ok,Next};
        error -> {reply,{error,invalid_input_routes},S}
    end;
on_call({register,Pid},_,#{sources := Sources} = S) when is_pid(Pid),node(Pid)=:=node(),map_size(Sources)<16 ->
    try
        Offer = gen_server:call(Pid,describe,100),Key = maps:get(source_key,Offer),
        case publication_allowed(Key) of
            true -> ok;false -> throw(on_air_required)
        end,
        false = maps:is_key(Key,Sources),
        _ = ba_stream_format:offer(Key,maps:get(incarnation,Offer),Offer),
        Ref = monitor(process,Pid),Entry = #{pid => Pid,monitor => Ref,offer => Offer},
        {reply,ok,announce_publication(Key,S#{sources := Sources#{Key => Entry}})}
    catch throw:on_air_required -> {reply,{error,on_air_required},S};
          _:_ -> {reply,{error,invalid_or_duplicate_publication},S} end;
on_call({contract,Direction,Peer,Key,Id,Revision},_,#{contracts := Contracts} = S) ->
    try
        true = Direction=:=publish orelse Direction=:=receive_audio,
        true = ba_hex:valid(Peer,64),true = ba_hex:valid(Id,32),
        true = is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128,
        true = is_integer(Revision) andalso Revision>0 andalso Revision=<9007199254740991,
        ContractKey = {Direction,Peer,Key},
        true = maps:is_key(ContractKey,Contracts) orelse map_size(Contracts)<32,
        Contract = #{id => Id,revision => Revision},
        case maps:get(ContractKey,Contracts,undefined) of
            Contract -> {reply,ok,S};
            #{id := Id,revision := Old} when Revision<Old -> {reply,{error,stale_contract},S};
            _ -> Next = stop_contract(ContractKey,S),
                 {reply,ok,Next#{contracts := Contracts#{ContractKey => Contract}}}
        end
    catch _:_ -> {reply,{error,invalid_contract},S} end;
on_call({clear_contract,Direction,Peer,Key},_,S) when Direction=:=publish;Direction=:=receive_audio ->
    C = {Direction,Peer,Key},Next = stop_contract(C,S),
    {reply,ok,Next#{contracts := maps:remove(C,maps:get(contracts,S))}};
on_call({subscribe,Peer,Key,channel},_,#{subscriptions := Items,offers := Offers} = S) when map_size(Items)<16 ->
    Existing = lists:any(fun(R) -> I = maps:get(intent,R),maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key end,maps:values(Items)),
    case {Existing,maps:find({Peer,Key},Offers),session()} of
        {false,{ok,O},{ok,Session}} ->
            I = ba_subscription:new(Session,Peer,O,channel),Id = maps:get(id,I),
            Next = persist(S#{subscriptions := Items#{Id => waiting(I)}}),
            {reply,{ok,Id},restore_one(Id,Next)};
        {true,_,_} -> {reply,{error,already_subscribed},S};
        _ -> {reply,{error,source_unavailable},S}
    end;
on_call({stop,Id},_,S) -> {reply,ok,unsubscribe(Id,S)};
on_call(stop,_,S) ->
    Next = lists:foldl(fun unsubscribe/2,S,maps:keys(maps:get(subscriptions,S))),{reply,ok,Next};
on_call(forget_subscription,From,S) -> on_call(stop,From,S);
on_call({playback,Id,Action},_,#{subscriptions := Items} = S) when Action=:=start;Action=:=stop ->
    case maps:find(Id,Items) of
        {ok,#{intent := I} = R} ->
            Playing = Action=:=start,
            Result = case {Playing,maps:get(state,R),maps:get(source_paused,R,false)} of
                {false,_,_} -> disable_output(R),{ok,R#{mix_ready => false}};
                {true,active,false} -> {ok,enable_output(R)};
                {true,active,true} -> {ok,R#{mix_ready => false}};
                _ -> {error,subscription_not_active}
            end,
            case Result of
                {ok,NextR} -> {reply,ok,persist(S#{subscriptions := Items#{Id := NextR#{intent := I#{playing := Playing}}}})};
                Error -> {reply,Error,S}
            end;
        error -> {reply,{error,unknown_subscription},S}
    end;
on_call(suspend,_,S) -> {reply,ok,disconnect_all(S#{suspended := true})};
on_call(resume,_,S) ->
    After=erlang:monotonic_time(nanosecond),
    resync_clock(resume),
    {reply,ok,queue(disconnect_all(S#{suspended := false,resume_after := After}))};
on_call(_,_,S) -> {reply,{error,unsupported_request},S}.
%% A path notification is a discovery hint, not proof that authenticated media
%% or the reference clock failed. Their own checks fence real failures.
%% Restarting acquisition here creates repeated audio bursts.
handle_cast(network_changed,S) ->
    %% Media workers check their addresses now instead of at their next poll;
    %% they reconnect only if the addresses really changed.
    [P ! network_hint || P <- ba_audio_sup:media()],
    {noreply,S};
handle_cast(neighbours_changed,S) -> {noreply,queue(S)};
handle_cast({keep_output,Keep},S) -> {noreply,hold_output(S#{keep => Keep})};
handle_cast(_,S) -> {noreply,S}.
on_info({publication,Peer,Body},S) -> {noreply,receive_publication(Peer,Body,S)};
%% A Device could not open this Device's stream from Key: still on air, the
%% promise stands again; otherwise this Device says off air.
on_info({not_kept,Key,Seen},#{sources := Sources}=S) ->
    case maps:is_key(Key,Sources) of
        true -> ba_gossip:renew(<<"publication:",Key/binary>>,Seen),{noreply,S};
        false -> {noreply,announce_publication(Key,S)}
    end;
on_info({publication_observed,Peer,Key},S) ->
    {noreply,publication_lapse({Peer,Key},S)};
on_info(audio_engine_ready,S) -> {noreply,queue(ba_stream_routing:reset(S))};
on_info({audio_input,Pid,Ssrc,Conn,Peer},S) ->
    case transport(Pid,S) of
        {receiver,_,#{intent := #{source_key := Key},attempt := Attempt}=R} ->
            Target={Peer,ba_stream_routing:wire(Key,maps:get(incarnation,R,<<>>)),Attempt},
            case maps:find(initially_held,R) of
                {ok,Held} -> {noreply,ba_stream_routing:track(Pid,Ssrc,Conn,Target,Held,S)};
                error -> {noreply,ba_stream_routing:track(Pid,Ssrc,Conn,Target,S)}
            end;
        _ -> {noreply,S}
    end;
on_info({audio_input_closed,Pid},S) -> {noreply,ba_stream_routing:remove(Pid,S)};
on_info({ba_audio_engine,Engine,#{event := <<"duplicate_observations">>,observations := Rows}},#{feeds := _}=S) ->
    case Engine=:=ba_session_scope:whereis(ba_audio_engine) of
        true -> {noreply,ba_stream_routing:observe(Rows,S)};
        false -> {noreply,S}
    end;
%% The native engine measures each primary's original packet progress;
%% recovered packets must not hide a stalled input behind aggregate progress.
on_info({ba_audio_engine,Engine,#{event := <<"input_stalled">>,ssrc := Ssrc,conn := Conn}},S) ->
    case Engine=:=ba_session_scope:whereis(ba_audio_engine) of
        true ->
            Workers=[P || {P,{I,C,_,_}} <- maps:to_list(maps:get(route_inputs,S,#{})),I=:=Ssrc,C=:=Conn],
            {noreply,lists:foldl(fun ba_stream_routing:stalled/2,S,Workers)};
        false -> {noreply,S}
    end;
on_info({ba_audio_engine,Engine,#{event := <<"input_source">>,ssrc := Ssrc,conn := Conn}},S) ->
    case Engine=:=ba_session_scope:whereis(ba_audio_engine) of
        true -> {noreply,S#{active_inputs => (maps:get(active_inputs,S,#{}))#{Ssrc => Conn}}};
        false -> {noreply,S}
    end;
on_info({audio_fresh,Pid,Fresh},S) when is_boolean(Fresh) ->
    {noreply,set_fresh(Pid,Fresh,S)};
on_info(probe_feeds,S) ->
    {noreply,ba_stream_routing:probe(S)};
on_info(retry_pending_listeners,S) ->
    Pending=maps:get(pending_listeners,S,#{}),
    Next=lists:foldl(fun({{Peer,Key},V},Acc) -> admit(Peer,Key,V,Acc) end,
        maps:remove(pending_timer,S),maps:to_list(Pending)),
    {noreply,schedule_pending_listeners(Next)};
on_info(audio_clock_ready,#{lapses := Lapses}=S) ->
    %% Resume can change the relationship between UTC and monotonic time.
    {noreply,queue(lists:foldl(fun publication_lapse/2,S,maps:keys(Lapses)))};
on_info(response_time_ready,S) -> {noreply,queue(maps:remove(activity,S))};
on_info({gossip_processed,{Pub,Ref},At},#{searches := Searches}=S) ->
    case maps:get(Pub,Searches,undefined) of
        #{next := {awaiting,Ref},depth := Depth,pending := Pending}=R ->
            Next=R#{next := At+?SEEK_INTERVAL_MS},
            Seek=case {Depth,Pending} of {0,[]} -> Next#{retry => At+?SEARCH_RETRY_MS};_ -> Next end,
            {noreply,queue(S#{searches := Searches#{Pub := Seek}})};
        _ -> {noreply,S}
    end;
%% A stream setup record addressed to this Device (ba_gossip:direct/3); an
%% older one than already seen from that Device about that source is late.
on_info({stream_setup,Peer,Rev,{Kind,Key,V}},S) ->
    Seen=maps:get(seen,S,#{}),
    case Rev > maps:get({Peer,Kind,Key},Seen,0) of
        false -> {noreply,S};
        true ->
            Next=S#{seen => Seen#{{Peer,Kind,Key} => Rev}},
            {noreply,case Kind of
                listen -> listened(Peer,Key,V,Next);
                stream -> answered(Peer,Key,V,Next);
                flow ->
                    ba_stream_routing:received_flow(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                observation ->
                    ba_stream_routing:received_observation(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                seek -> sought(Peer,Key,V,Next);
                feed -> fed(Peer,Key,V,Next)
            end}
    end;
%% Workers push bounded topology changes; graph readers use the published copy.
on_info({media_connection,Pid,Info},S) ->
    case transport(Pid,S) of
        none -> {noreply,S};
        {_,_,R} ->
            Named=case maps:find(source,R) of
                {ok,Key} -> Info#{source_key => Key};
                error -> Info
            end,
            {noreply,S#{connections => (maps:get(connections,S,#{}))#{Pid => Named}}}
    end;
%% The engine's endpoint for an attempt: the listener sends it, the
%% publisher answers with it.
on_info({audio_signal,Pid,P},S) ->
    case transport(Pid,S) of
        {receiver,Id,R} -> {noreply,put_sub(Id,listen(R,P),S)};
        {provider,Key,R} -> {noreply,S#{providers := (maps:get(providers,S))#{Key := answer(Key,R,P)}}};
        none -> {noreply,reject(S)}
    end;
on_info({audio_transport,Pid,open},S) ->
    case transport(Pid,S) of
        {receiver,{path,Id,Peer},R} ->
            kept(R,true),
            Open=start_playback(R#{state := active,fresh => false}),
            {noreply,promote_path(Id,Peer,Open,S)};
        {receiver,Id,R} ->
            kept(R,true),
            {noreply,put_sub(Id,start_playback(R#{state := active,fresh => false}),S)};
        {provider,_,_} -> {noreply,S};
        none -> {noreply,reject(S)}
    end;

on_info({publication_rebound,Pid,Offer},#{sources := Sources}=S) ->
    case [{K,E} || {K,#{pid := P}=E} <- maps:to_list(Sources),P=:=Pid] of
        [{Key,E}] ->
            Next = lists:foldl(fun({{_,Source}=K,R},Acc) ->
                case element(1,ba_stream_routing:unwire(Source))=:=Key of
                    true -> close_provider(K,R,publication_rebound,Acc);
                    false -> Acc
                end
            end,S,maps:to_list(maps:get(providers,S))),
            {noreply,announce_publication(Key,Next#{sources := Sources#{Key := E#{offer := Offer}}})};
        _ -> {noreply,reject(S)}
    end;
%% Pause travels in the publication promise; listeners follow it there.
on_info({publication_state,Pid,B},#{sources := Sources} = S) ->
    case [{Key,E} || {Key,#{pid := P}=E} <- maps:to_list(Sources),P=:=Pid] of
        [{Key,#{offer := O}=E}] ->
            Next=S#{sources := Sources#{Key := E#{offer := O#{paused := B}}}},
            {noreply,case maps:get(paused,O)=:=B of true -> Next;false -> announce_publication(Key,Next) end};
        _ -> {noreply,reject(S)}
    end;
on_info({retry_audio_path,Id,Peer},S) ->
    {noreply,queue(S#{path_retry => maps:remove({Id,Peer},maps:get(path_retry,S,#{}))})};
on_info({'DOWN',Ref,process,Pid,Reason},S) ->
    Next = case transport(Pid,S) of
        {receiver,{path,Id,Peer},_} ->
            Remaining=maps:remove({Id,Peer},maps:get(audio_paths,S,#{})),
            retry_path(Id,Peer,after_exit(Id,Peer,Reason,S#{audio_paths => Remaining}));
        {receiver,Id,R} ->
            Failure = ba_diagnostics:reason(Reason),
            Available=after_exit(Id,upstream(R),Reason,S),
            case {Failure,alternate_path(Id,S)} of
                {_,{Peer,Path}} ->
                    Retrying=retry_path(Id,upstream(R),Available),
                    promote_path(Id,Peer,Path,put_sub(Id,closed(Id,R),Retrying));
                {normal,_} -> put_sub(Id,closed(Id,R),S);
                %% The stream stopped without the publisher closing it.
                _ -> kept(R,false),put_sub(Id,(closed(Id,R))#{error => Failure},ba_diagnostics:count(Failure,Available))
            end;
        {provider,Key,R} ->
            logger:notice("Native provider exited: ~p",[ba_diagnostics:reason(Reason)]),
            refuse(Key,maps:get(attempt,R),<<"closed">>),
            Removed = S#{providers := maps:remove(Key,maps:get(providers,S)),
                         closed => (maps:get(closed,S,#{}))#{Key => maps:get(attempt,R)}},
            case Reason of normal -> Removed;_ -> ba_diagnostics:count(Reason,Removed) end;
        none -> S
    end,
    Tracked=ba_stream_routing:remove(Pid,Next),
    OldSources = maps:get(sources,Tracked),
    Sources = maps:filter(fun(_,#{monitor := M}) -> M=/=Ref end,OldSources),
    Updated=Tracked#{sources := Sources,connections => maps:remove(Pid,maps:get(connections,Tracked,#{}))},
    {noreply,lists:foldl(fun announce_publication/2,Updated,maps:keys(OldSources)--maps:keys(Sources))};
on_info({audio_measurement,Name,Value},S) when is_atom(Name),is_integer(Value),Value>=0 ->
    Entry=#{at_ms => erlang:system_time(millisecond),value => Value},
    {noreply,S#{measurements => maps:update_with(Name,fun(History) ->
        lists:sublist([Entry|History],?MEASUREMENT_HISTORY)
    end,[Entry],maps:get(measurements,S,#{}))}};
on_info(_,S) -> {noreply,S}.

%% No periodic sweep: events run work immediately, and only pending work
%% schedules a wakeup. Durations use monotonic time; a gossip lapse is
%% revalidated against the stored observation and UTC when its deadline fires.
reconcile_published(S) ->
    Next=publish(reconcile(S)),
    notify(S,Next),Next.

reconcile(S) ->
    Now=now_ms(),
    Lapses=maps:get(lapses,S),
    Checked=maps:fold(fun
        (Key,At,Acc) when is_integer(At),At=<Now -> publication_lapse(Key,Acc);
        (_,_,Acc) -> Acc
    end,S,Lapses),
    Next=resend(Checked),
    Pending=restores(Next),
    Recovered=case lists:any(fun({_,At}) -> At=<Now end,Pending) andalso clock_ready(Next) of
        true -> lists:foldl(fun
            ({Id,At},Acc) when At=<Now -> restore_one(Id,Acc);
            (_,Acc) -> Acc
        end,Next,Pending);
        false -> Next
    end,
    Routed=send_due_seeks(sync_neighbours(Recovered),Now),
    schedule(hold_output(report_activity(Routed))).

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
    Usable=fun(P) -> lists:member(P,Peers) andalso path_usable(Pub,P,S) end,
    Paths=maps:filter(fun
        ({Sub,P},Path) when Sub=:=Id ->
            case Usable(P) of
                true -> true;
                false -> withdraw(Path),close_receiver({path,Id,P},Path),false
            end;
        (_,_) -> true
    end,maps:get(audio_paths,S,#{})),
    Next=S#{audio_paths => Paths},
    case is_pid(maps:get(media,R,undefined)) andalso not Usable(upstream(R)) of
        false -> Next;
        true ->
            withdraw(R),
            Closed=put_sub(Id,close_receiver(Id,R),Next),
            case alternate_path(Id,Closed) of
                {Peer,Path} -> promote_path(Id,Peer,Path,Closed);
                none -> Closed
            end
    end.

fill_paths(Id,R,Pub,Peers,S) ->
    Paths=maps:get(audio_paths,S,#{}),
    Standbys=[Peer || {Sub,Peer} <- maps:keys(Paths),Sub=:=Id],
    HasPrimary=is_pid(maps:get(media,R,undefined)),
    Connected=case HasPrimary of true -> [upstream(R)|Standbys];false -> Standbys end,
    Confirmed=confirmed_for(Pub,Peers,S),
    Retry=maps:get(path_retry,S,#{}),
    Available=[Peer || Peer <- Confirmed--Connected,not maps:is_key({Id,Peer},Retry)],
    Candidates=prioritize(Id,Available,S),
    Missing=?UPSTREAM_LIMIT-length(Connected),
    ToSeek=case length(Candidates)<Missing of true -> Peers--Confirmed--Connected;false -> [] end,
    Next=ensure_search(Pub,ToSeek,S),
    case {HasPrimary,maps:get(state,R),Missing,Candidates} of
        {false,_,_,[Primary|_]} -> open_primary(Id,R#{upstream => Primary},Next);
        {true,active,N,[Standby|_]} when N>0 -> open_path(Id,Standby,R,Next);
        _ -> Next
    end.

schedule(#{subscriptions := Subs,lapses := Lapses}=S) ->
    Resends=[At || #{resend_at := At,media := P}=R <- maps:values(Subs)++maps:values(maps:get(audio_paths,S,#{})),
                   is_pid(P),not is_map_key(answer,R)],
    Expiries=[At || At <- maps:values(Lapses),is_integer(At)],
    Now=now_ms(),
    %% A past-due restore that did not start is waiting for a prerequisite
    %% (e.g. a custom clock adapter without a readiness event).
    Retries=[case At=<Now of true -> Now+?BLOCKED_RETRY_MS;false -> At end || {_,At} <- restores(S)],
    Searches=maps:values(maps:get(searches,S,#{})),
    Seeks=[At || #{pending := [_|_],next := At} <- Searches,is_integer(At)],
    SeekRetries=[At || #{pending := [],retry := At} <- Searches],
    case Resends++Expiries++Retries++Seeks++SeekRetries of
        [] -> arm(undefined,S);
        Deadlines -> arm(lists:min(Deadlines),S)
    end.

arm(Due,#{timer := {_,Due}}=S) -> S;
arm(Due,S) ->
    case maps:get(timer,S,undefined) of
        {Ref,_} -> _=erlang:cancel_timer(Ref);
        undefined -> ok
    end,
    case Due of
        undefined -> S#{timer => undefined};
        _ -> S#{timer => {erlang:start_timer(Due,self(),work,[{abs,true}]),Due}}
    end.

report_activity(#{subscriptions := Subs}=S) ->
    Known=lists:sort(maps:keys(Subs)),
    Playing=lists:sort([Id || {Id,#{state := active,mix_ready := true,intent := #{playing := true}}} <- maps:to_list(Subs)]),
    Failed=lists:any(fun(#{intent := I}=R) -> maps:get(playing,I,false) andalso maps:is_key(error,R) end,maps:values(Subs)),
    case {Known,Playing,Failed} of
        Activity when Activity=:=map_get(activity,S) -> S;
        Activity -> ba_response_time:activity(Known,Playing,Failed),S#{activity => Activity}
    end.

%% ---- Publisher side ---------------------------------------------------------------
%% A listener's `listen:`: stopped (null), the same endpoint again (answered
%% again: the listener has not heard the answer), the same attempt with a new
%% endpoint (more candidates or an ICE restart), an attempt this side already
%% closed (closed again), or a new attempt.
listened(Peer,Key,null,S) ->
    Pending=maps:remove({Peer,Key},maps:get(pending_listeners,S,#{})),
    Next=S#{pending_listeners => Pending},
    case maps:find({Peer,Key},maps:get(providers,Next)) of
        {ok,R} -> close_provider({Peer,Key},R,remote_close,Next);
        error -> Next
    end;
listened(Peer,Key,#{<<"attempt">> := Attempt}=V,#{providers := Providers}=S) ->
    case {maps:find({Peer,Key},Providers),maps:get({Peer,Key},maps:get(closed,S,#{}),none)} of
        {{ok,#{attempt := Attempt,listen := V}=R},_} ->
            [ba_stream_routing:send(Peer,<<"stream:",Key/binary>>,fun() -> A end) || A <- [maps:get(answer,R,undefined)],A=/=undefined],S;
        {{ok,#{attempt := Attempt,media := Media}=R},_} ->
            gen_server:cast(Media,{signal,ba_stream_format:endpoint(V)}),
            S#{providers := Providers#{{Peer,Key} := (maps:remove(answer,R))#{listen := V}}};
        {error,Attempt} -> refuse({Peer,Key},Attempt,<<"closed">>),S;
        {{ok,Old},_} ->
            %% Replaced by the listener's new attempt: no "closed" answer, the
            %% new attempt's answer follows.
            admit(Peer,Key,V,stop_provider({Peer,Key},Old,replaced,S));
        {error,_} -> admit(Peer,Key,V,S)
    end.

admit(Peer,Key,#{<<"incarnation">> := Inc,<<"attempt">> := Attempt}=V,#{providers := Providers}=S) ->
    {Source0,_}=ba_stream_routing:unwire(Key),
    case {provider_source(Source0,Inc,S),maps:is_key({publish,Peer,Source0},maps:get(contracts,S))} of
        {{ok,#{offer := #{incarnation := Inc}}=Source},true} when map_size(Providers)<16 ->
            Pending=maps:remove({Peer,Key},maps:get(pending_listeners,S,#{})),
            start_provider({Peer,Key},Attempt,V,Source,S#{pending_listeners => Pending});
        {{ok,#{offer := #{incarnation := Inc}}},true} -> refuse({Peer,Key},Attempt,<<"capacity">>),S;
        {{ok,_},_} -> refuse({Peer,Key},Attempt,<<"contract">>),S;
        {error,true} -> pending_listener(Peer,Key,V,S);
        _ ->
            refuse({Peer,Key},Attempt,<<"unavailable">>),
            S#{pending_listeners => maps:remove({Peer,Key},maps:get(pending_listeners,S,#{}))}
    end.

pending_listener(Peer,Key,V,S) ->
    Pending=maps:get(pending_listeners,S,#{}),
    case maps:is_key({Peer,Key},Pending) orelse map_size(Pending)<32 of
        true -> schedule_pending_listeners(S#{pending_listeners => Pending#{{Peer,Key} => V}});
        false -> refuse({Peer,Key},maps:get(<<"attempt">>,V),<<"capacity">>),S
    end.

schedule_pending_listeners(#{pending_listeners := Pending}=S) when map_size(Pending)>0,not is_map_key(pending_timer,S) ->
    erlang:send_after(1000,self(),retry_pending_listeners),S#{pending_timer => true};
schedule_pending_listeners(S) -> S.

provider_source(Key,Inc,#{sources := Sources,subscriptions := Subs}=S) ->
    case maps:find(Key,Sources) of
        {ok,#{offer := #{incarnation := Inc}}=Source} -> {ok,Source};
        _ ->
            case [#{pid => P,offer => #{incarnation => Inc,profiles => #{channel => D}}} ||
                    #{intent := #{source_key := K},incarnation := I,state := active,fresh := true,media := P,descriptor := D} <-
                        maps:values(Subs)++maps:values(maps:get(audio_paths,S,#{})),
                    K=:=Key,I=:=Inc,is_pid(P)] of
                [Source|_] -> {ok,Source};
                _ -> error
            end
    end.

start_provider({Peer,Wire}=ProviderKey,Attempt,V,#{pid := Source,offer := #{profiles := #{channel := D}}},#{providers := Providers}=S) ->
    {Key,_}=ba_stream_routing:unwire(Wire),
    R = #{source => Key,attempt => Attempt,descriptor => D,listen => V},
    case media((worker(provider,Peer,Key,R))#{source_pid => Source,held => maps:get(<<"held">>,V,false)}) of
        {ok,Pid} ->
            Attached = try gen_server:call(Source,{attach,Pid},100) catch exit:_ -> unavailable end,
            case Attached of
                ok ->
                    Ref = monitor(process,Pid),
                    gen_server:cast(Pid,{signal,ba_stream_format:endpoint(V)}),
                    S#{providers := Providers#{ProviderKey => R#{media => Pid,monitor => Ref}}};
                _ ->
                    logger:warning("Native provider attach failed: ~p",[Attached]),
                    stop_worker(Pid),
                    refuse(ProviderKey,Attempt,<<"unavailable">>),S
            end;
        _ -> refuse(ProviderKey,Attempt,<<"transport">>),S
    end.

%% The answer is kept, to repeat it to a repeated endpoint.
answer({Peer,Key},#{attempt := Attempt}=R,P) ->
    case ba_stream_routing:send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:answer(Attempt,P) end) of
        undefined -> R;
        A -> R#{answer => A}
    end.
refuse({Peer,Key},Attempt,Reason) ->
    ba_stream_routing:send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:refused(Attempt,Reason) end).

%% ---- Listener side ----------------------------------------------------------------
%% The endpoint for the current attempt, sent now and again until answered.
listen(#{intent := #{source_key := Key},incarnation := Inc,attempt := Attempt}=R,
       #{<<"public">> := Public,<<"ice">> := Sdp}) ->
    Peer=upstream(R),
    Held=maps:get(initially_held,R,false),
    case ba_stream_routing:send(Peer,<<"listen:",(ba_stream_routing:wire(Key,Inc))/binary>>,
            fun() -> ba_stream_format:listen(Inc,Attempt,Public,Sdp,Held) end) of
        undefined -> R;
        V -> (maps:without([answer],R))#{listen => V,resend_at => now_ms()+?RESEND_MS}
    end.
%% Endpoints not answered yet go again.
resend(#{subscriptions := Subs}=S) ->
    Now=now_ms(),
    Resend=fun
        (_,#{intent := #{source_key := Key},listen := V,resend_at := At,media := M}=R)
                when is_pid(M),At=<Now,not is_map_key(answer,R) ->
            ba_stream_routing:send(upstream(R),<<"listen:",(ba_stream_routing:wire(Key,maps:get(incarnation,R,<<>>)))/binary>>,fun() -> V end),R#{resend_at := Now+?RESEND_MS};
        (_,R) -> R
    end,
    S#{subscriptions := maps:map(Resend,Subs),audio_paths => maps:map(Resend,maps:get(audio_paths,S,#{}))}.
%% No longer listening to Peer's Key: the publisher closes its side.
withdraw(#{intent := #{source_key := Key}}=R) ->
    ba_stream_routing:send(upstream(R),<<"listen:",(ba_stream_routing:wire(Key,maps:get(incarnation,R,<<>>)))/binary>>,fun() -> null end).

upstream(#{upstream := Peer}) -> Peer;
upstream(#{intent := #{device := Peer}}) -> Peer.

%% The publisher's answer, if it answers the current attempt; a repeat of the
%% answer already taken changes nothing.
answered(Peer,Key,V,#{subscriptions := Subs}=S) ->
    Attempt=maps:get(<<"attempt">>,V),
    Paths=[{{path,Id,P},R} || {{Id,P},R} <- maps:to_list(maps:get(audio_paths,S,#{}))],
    case [{Id,R} || {Id,#{intent := #{source_key := K},attempt := A}=R} <- maps:to_list(Subs)++Paths,
            upstream(R)=:=Peer,ba_stream_routing:wire(K,maps:get(incarnation,R,<<>>))=:=Key,A=:=Attempt,is_pid(maps:get(media,R))] of
        [{Id,R}] ->
            case V of
                #{<<"refused">> := Reason0} when is_tuple(Id) ->
                    {path,Parent,RoutePeer}=Id,
                    _=close_receiver(Id,R),
                    retry_path(Parent,RoutePeer,refused_by(Parent,RoutePeer,Reason0,
                        S#{audio_paths => maps:remove({Parent,RoutePeer},maps:get(audio_paths,S,#{}))}));
                #{<<"refused">> := Reason} ->
                    Next=retry_path(Id,Peer,refused_by(Id,Peer,Reason,put_sub(Id,(close_receiver(Id,R))#{error => Reason},S))),
                    case alternate_path(Id,Next) of
                        {Other,Path} -> promote_path(Id,Other,Path,Next);
                        none -> Next
                    end;
                _ when map_get(answer,R)=:=V -> S;
                _ -> gen_server:cast(maps:get(media,R),{signal,ba_stream_format:stream(V)}),put_sub(Id,R#{answer => V},S)
            end;
        %% An answer to an attempt that already ended.
        [] -> ba_diagnostics:count(stale_media_signal,S)
    end.

%% A media worker on the engine; without a Session runtime there is none.
media(Args) -> try ba_audio_sup:start_media(Args) catch _:_ -> {error,unavailable} end.
worker(Role,Peer,Id,R) -> #{role => Role,owner => self(),peer => Peer,subscription => Id,
    attempt => maps:get(attempt,R),descriptor => maps:get(descriptor,R)}.
restores(#{suspended := true}) -> [];
restores(#{subscriptions := Items}=S) ->
    [{Id,At} || {Id,#{retry_at := At}=R} <- maps:to_list(Items),restore_offer(R,S)=/=error].

restore_offer(#{media := undefined,state := State,intent := #{device := Peer,source_key := Key}},
              #{suspended := false,offers := Offers,contracts := Contracts})
        when State=/=opening,State=/=searching ->
    case maps:is_key({receive_audio,Peer,Key},Contracts) of
        true -> maps:find({Peer,Key},Offers);
        false -> error
    end;
restore_offer(_,_) -> error.

restore_one(Id,#{subscriptions := Items}=S) ->
    #{intent := #{session := Session,source_key := Key}}=R=maps:get(Id,Items),
    case restore_offer(R,S) of
        {ok,#{incarnation := Inc,paused := Paused,profiles := #{channel := D}}} ->
            case session() of
                {ok,Session} ->
                    case backend_missing(D) of
                        true -> put_sub(Id,R#{state := waiting_for_backend,error => missing_backend_reason(D),retry_at := now_ms()+1000},S);
                        false -> open(Id,R#{source => Key,incarnation => Inc,descriptor => D,source_paused => Paused,attempt => fresh()},S)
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
            fill_paths(Id,Searching,{Origin,Key,Inc},Peers,put_sub(Id,Searching,S));
        _ -> put_sub(Id,R#{retry_at := now_ms()+1000},S)
    end.

open_primary(Id,R,S) ->
    case media(worker(receiver,upstream(R),Id,R)) of
        {ok,Pid} ->
            Ref = monitor(process,Pid),
            put_sub(Id,(maps:remove(error,R))#{state := opening,media := Pid,monitor => Ref,initially_held => false},S);
        _ -> put_sub(Id,(closed(Id,R))#{error => transport_unavailable},S)
    end.

open_path(Id,Peer,R,S) ->
    Path=(maps:without([monitor,listen,answer,resend_at,error,mix_ready],R))#{
        upstream => Peer,attempt => fresh(),initially_held => true},
    case media(worker(receiver,Peer,Id,Path)) of
        {ok,Pid} ->
            Ref=monitor(process,Pid),
            put_sub({path,Id,Peer},Path#{state := opening,media := Pid,monitor => Ref},S);
        _ -> retry_path(Id,Peer,S)
    end.

%% Prefer another confirmed route after a refusal or setup timeout.
%% Keep the failed peer eligible when it is the only choice.
prioritize(Id,Peers,S) ->
    Now=now_ms(),Deferred=maps:get(refused,S,#{}),
    {Later,First}=lists:partition(fun(P) -> maps:get({Id,P},Deferred,Now)>Now end,Peers),
    First++Later.

after_exit(Id,Peer,engine_setup_timeout,S) -> defer_peer(Id,Peer,S);
after_exit(_,_,_,S) -> S.

refused_by(Id,Peer,<<"capacity">>,S) -> defer_peer(Id,Peer,S);
refused_by(_,_,_,S) -> S.

defer_peer(Id,Peer,S) ->
    Now=now_ms(),
    Live=maps:filter(fun(_,Until) -> Until>Now end,maps:get(refused,S,#{})),
    S#{refused => Live#{{Id,Peer} => Now+?REFUSED_MS}}.

retry_path(Id,Peer,S) ->
    Retry=maps:get(path_retry,S,#{}),
    case maps:is_key({Id,Peer},Retry) of
        true -> S;
        false ->
            erlang:send_after(1000,self(),{retry_audio_path,Id,Peer}),
            S#{path_retry => Retry#{{Id,Peer} => true}}
    end.
%% While a stream is meant to play and its publisher is on air, the engine
%% keeps its output open between attempts (a network change, a failed ICE
%% check): on iPhone a closed output ends the audio session, a background app
%% cannot open it again and the OS suspends the app until it is opened.
%% Keep: the speaker is on in a live Session. The engine opens the output and
%% keeps it running, silent between streams, on every platform: neither the app
%% nor an attached Bluetooth speaker may go to sleep while the Session is alive.
hold_output(#{suspended := Suspended,offers := Offers,subscriptions := Subs}=S) ->
    Hold=not Suspended andalso lists:any(fun(#{intent := #{device := Peer,source_key := Key}=I}) ->
        maps:get(playing,I,false) andalso maps:is_key({Peer,Key},Offers) end,maps:values(Subs)),
    Keep=not Suspended andalso maps:get(keep,S,false),
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> maps:remove(held,S);
        Engine ->
            case maps:get(held,S,undefined) of
                {Engine,Hold,Keep} -> S;
                _ -> _=ba_audio_engine:send_command(Engine,#{op => hold_output,hold => Hold,keep => Keep}),S#{held => {Engine,Hold,Keep}}
            end
    end.
clock_ready(S) ->
    Module = ba_settings:app(audio_clock_adapter,ba_clock),
    try ba_subscription:clock_ready(Module:status(),maps:get(resume_after,S)) catch _:_ -> false end.
start_playback(#{intent := #{playing := true},source_paused := false} = R) ->
    enable_output(R);
start_playback(R) -> R.
enable_output(#{media := P}=R) ->
    native_output(P,{output,play}),
    maps:remove(error,R#{mix_ready => true}).
%% A publisher's promise about one of its sources: on air with an offer, or
%% off air (null). It stays in force until the publisher promises otherwise;
%% gossip hands over only newer revisions, so the newest one wins here too.
receive_publication(Peer,#{<<"source">> := Key,<<"revision">> := Rev}=Body,#{publications := Known}=S) ->
    Ref={Peer,Key},
    case Rev>maps:get(<<"revision">>,maps:get(Ref,Known,#{}),0) of
        false -> S;
        true ->
            Next=S#{publications := Known#{Ref => Body}},
            follow_pause(Ref,offer(Ref,update_lapse(Ref,Next)))
    end.

%% The offer follows the newest publication, unless that publication lapsed.
offer({_,Key}=Ref,S) ->
    case allowed(Ref,S) of
        false -> remove_offer(Ref,S);
        true ->
            #{<<"offer">> := Wire}=maps:get(Ref,maps:get(publications,S)),
            Inc=maps:get(<<"incarnation">>,Wire),
            Updated=case maps:get(Ref,maps:get(offers,S),undefined) of
                #{incarnation := Old} when Old=/=Inc -> remove_offer(Ref,S);
                _ -> S
            end,
            Offer=#{name => maps:get(<<"name">>,Wire),source_key => Key,incarnation => Inc,
                paused => maps:get(<<"paused">>,Wire),profiles => #{channel => ba_stream_format:descriptor(Wire)}},
            Updated#{offers := (maps:get(offers,Updated))#{Ref => Offer}}
    end.
%% A publisher paused or resumed its source: open streams of it follow.
follow_pause({Peer,Key}=Ref,#{offers := Offers,subscriptions := Subs}=S) ->
    case maps:find(Ref,Offers) of
        {ok,#{paused := B}} ->
            S#{subscriptions := maps:map(fun(_,#{intent := #{device := P,source_key := K}}=R) ->
                case P=:=Peer andalso K=:=Key andalso is_pid(maps:get(media,R)) andalso maps:get(source_paused,R,B)=/=B of
                    true -> _ = disable_output(R),start_playback(R#{source_paused => B,mix_ready => false});
                    false -> R
                end
            end,Subs)};
        error -> S
    end.
allowed({Peer,_}=Ref,#{publications := Known,lapses := Lapses}) ->
    #{<<"offer">> := Wire}=maps:get(Ref,Known),
    Wire=/=null andalso not ba_device_state:blocked(Peer) andalso maps:get(Ref,Lapses,undefined)=/=lapsed.

%% ---- Kept promises (ba_gossip) ---------------------------------------------
%% A subscriber says whether the publication it opened was kept: the stream
%% opened, or it timed out or stopped without the publisher closing it. A
%% publication that lapsed (unanswered "not kept") loses its offer here:
%% streams close and retries stop until the publisher promises again.
kept(#{intent := #{device := Peer,source_key := Key}},Kept) ->
    ba_gossip:kept(Peer,<<"publication:",Key/binary>>,Kept).

publication_lapse(Ref,#{lapses := Old}=S) ->
    #{lapses := New}=Next=update_lapse(Ref,S),
    case {maps:get(Ref,Old,undefined),maps:get(Ref,New,undefined)} of
        {Same,Same} -> Next;
        {_,lapsed} -> offer(Ref,Next);
        {lapsed,_} -> offer(Ref,Next);
        _ -> Next
    end.

update_lapse({Peer,Key}=Ref,#{publications := Known,lapses := Lapses}=S) ->
    Delay=case maps:get(Ref,Known,undefined) of
        #{<<"offer">> := Wire,<<"revision">> := Rev} when Wire=/=null ->
            ba_gossip:lapse_delay(Peer,<<"publication:",Key/binary>>,Rev);
        _ -> undefined
    end,
    case Delay of
        undefined -> S#{lapses := maps:remove(Ref,Lapses)};
        0 ->
            [logger:notice("Publication ~ts of ~ts lapsed: not kept, no answer",[Key,binary:part(Peer,0,12)])
                || maps:get(Ref,Lapses,undefined)=/=lapsed],
            S#{lapses := Lapses#{Ref => lapsed}};
        Ms -> S#{lapses := Lapses#{Ref => now_ms()+Ms}}
    end.

remove_offer({Peer,Key}=Ref,#{offers := Offers}=S) ->
    case maps:is_key(Ref,Offers) of
        true -> stop_contract({receive_audio,Peer,Key},S#{offers := maps:remove(Ref,Offers)});
        false -> S
    end.

announce_publication(Key,#{sources := Sources}=S) ->
    Wire=case maps:find(Key,Sources) of
        {ok,#{offer := Offer}} -> ba_stream_format:offer(Key,maps:get(incarnation,Offer),Offer);
        error -> null
    end,
    %% refresh_levels is always false: meters are no longer gossiped. The field
    %% stays because older Devices require it in a publication.
    ba_gossip:promise(<<"publication:",Key/binary>>,#{<<"offer">> => Wire,<<"refresh_levels">> => false}),
    S.

session() ->
    try ba_session:current() of
        {ok,#{session := Session}} -> {ok,Session};
        _ -> {error,unavailable}
    catch exit:_ -> {error,unavailable} end.
membership() -> try ba_session:current() catch exit:_ -> {error,unavailable} end.
transport(Pid,S) ->
    Receivers = [{receiver,Id,R} || {Id,#{media := P}=R} <- maps:to_list(maps:get(subscriptions,S)),P=:=Pid],
    Paths = [{receiver,{path,Id,Peer},R} || {{Id,Peer},#{media := P}=R} <- maps:to_list(maps:get(audio_paths,S,#{})),P=:=Pid],
    Providers = [{provider,K,R} || {K,#{media := P}=R} <- maps:to_list(maps:get(providers,S)),P=:=Pid],
    case Receivers++Paths++Providers of [Match] -> Match;_ -> none end.
alternate_path(Id,S) ->
    Paths=[{Peer,R} || {{Sub,Peer},R} <- maps:to_list(maps:get(audio_paths,S,#{})),Sub=:=Id],
    Active=[{Peer,R} || {Peer,#{state := active}=R} <- Paths],
    case Active++Paths of
        [First|_] -> First;
        [] -> none
    end.
%% A usable neighbour may arrive before the first attempted path.
promote_path(Id,Peer,R,#{subscriptions := Subs}=S) ->
    case maps:get(Id,Subs) of
        #{state := active} -> put_sub({path,Id,Peer},R,S);
        Primary ->
            Paths0=maps:remove({Id,Peer},maps:get(audio_paths,S,#{})),
            Paths=case maps:get(media,Primary,undefined) of
                P when is_pid(P) -> Paths0#{{Id,upstream(Primary)} => Primary};
                _ -> Paths0
            end,
            Current=R#{intent := maps:get(intent,Primary)},
            Selected=case maps:get(state,Current) of active -> start_playback(Current);_ -> Current end,
            put_sub(Id,Selected,S#{audio_paths => Paths})
    end.
put_sub({path,Id,Peer},R,S) -> S#{audio_paths => (maps:get(audio_paths,S,#{}))#{{Id,Peer} => R}};
put_sub(Id,R,S) -> S#{subscriptions := (maps:get(subscriptions,S))#{Id := R}}.
closed(_,R) ->
    case maps:find(monitor,R) of {ok,Ref} -> demonitor(Ref,[flush]);error -> ok end,
    (maps:without([monitor,attempt,incarnation,descriptor,source_paused,mix_ready,listen,answer,resend_at,fresh],R))#{
        media := undefined,state := waiting_for_source,retry_at := now_ms()+1000}.
close_receiver(Id,R) ->
    case maps:get(media,R) of
        Pid when is_pid(Pid) -> stop_worker(Pid);
        _ -> ok
    end,closed(Id,R).
%% This side closes a listener's stream: it answers "closed" to that attempt.
%% A repeat of a closed attempt's endpoint is answered closed again.
close_provider(Key,R,Reason,S) ->
    refuse(Key,maps:get(attempt,R),<<"closed">>),
    Next=stop_provider(Key,R,Reason,S),
    Next#{closed => (maps:get(closed,Next,#{}))#{Key => maps:get(attempt,R)}}.
stop_provider(Key,R,Reason,S) ->
    logger:notice("Native provider closed: ~p",[Reason]),
    demonitor(maps:get(monitor,R),[flush]),stop_worker(maps:get(media,R)),
    S#{providers := maps:remove(Key,maps:get(providers,S))}.
stop_worker(Pid) -> gen_server:cast(Pid,close).
unsubscribe(Id,S) ->
    case maps:find(Id,maps:get(subscriptions,S)) of
        {ok,R} ->
            Next=close_paths(Id,S),withdraw(R),_ = close_receiver(Id,R),
            persist(Next#{subscriptions := maps:remove(Id,maps:get(subscriptions,Next))});
        error -> S
    end.
close_paths(Id,S) ->
    Paths=maps:get(audio_paths,S,#{}),
    [begin withdraw(R),close_receiver({path,Id,Peer},R) end || {{Sub,Peer},R} <- maps:to_list(Paths),Sub=:=Id],
    S#{audio_paths => maps:filter(fun({Sub,_},_) -> Sub=/=Id end,Paths)}.
disconnect_all(#{subscriptions := Items}=S) ->
    Next=lists:foldl(fun close_paths/2,S,maps:keys(Items)),
    Subs=maps:map(fun close_receiver/2,Items),
    lists:foldl(fun({K,R},Acc) -> close_provider(K,R,link_closed,Acc) end,
        Next#{subscriptions := Subs},maps:to_list(maps:get(providers,Next))).
stop_contract({Direction,Peer,Key},S) ->
    case Direction of
        receive_audio ->
            Next=lists:foldl(fun({Id,#{intent := I}},Acc) ->
                case maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key of
                    true -> close_paths(Id,Acc);false -> Acc
                end
            end,S,maps:to_list(maps:get(subscriptions,S))),
            Subs = maps:map(fun(Id,#{intent := I}=R) ->
                case maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key of
                    true -> case is_pid(maps:get(media,R)) of true -> withdraw(R);false -> ok end,close_receiver(Id,R);
                    false -> R
                end
            end,maps:get(subscriptions,Next)),Next#{subscriptions := Subs};
        publish ->
            Match=fun({P,Wire}) -> P=:=Peer andalso element(1,ba_stream_routing:unwire(Wire))=:=Key end,
            Next=S#{pending_listeners => maps:filter(fun(K,_) -> not Match(K) end,maps:get(pending_listeners,S,#{}))},
            lists:foldl(fun({PK,R},Acc) ->
                case Match(PK) of true -> close_provider(PK,R,contract_changed,Acc);false -> Acc end
            end,Next,maps:to_list(maps:get(providers,Next)))
    end.
persist(S) ->
    ok = ba_subscription:save(maps:map(fun(_,R) -> maps:get(intent,R) end,maps:get(subscriptions,S))),S.
reject(S) -> ba_diagnostics:count(invalid_control_or_attempt,S#{rejected := maps:get(rejected,S)+1}).
fresh() -> binary:encode_hex(crypto:strong_rand_bytes(16)).
now_ms() -> erlang:monotonic_time(millisecond).
terminate(_,S) ->
    [stop_worker(P) || #{media := P} <- maps:values(maps:get(subscriptions,S)),is_pid(P)],
    [stop_worker(P) || #{media := P} <- maps:values(maps:get(audio_paths,S,#{})),is_pid(P)],
    [stop_worker(maps:get(media,R)) || R <- maps:values(maps:get(providers,S))],ok.

format_status(Status) -> maps:map(fun(state,S) -> maps:with([suspended,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

resync_clock(Reason) ->
    Module = ba_settings:app(audio_clock_adapter,ba_clock),
    try case erlang:function_exported(Module,resync,1) of
        true -> Module:resync(Reason);false -> Module:resync()
    end catch _:_ -> unavailable end.

publish(#{publishing := true,subscriptions := Subs,providers := Providers}=S) ->
    Workers=maps:from_list([{{subscription,Id},Pid} || {Id,#{media := Pid}} <- maps:to_list(Subs),is_pid(Pid)]++
                           [{{provider,Id},Pid} || {Id,#{media := Pid}} <- maps:to_list(Providers),is_pid(Pid)]),
    View=snapshot_view(S),
    Paths=maps:get(audio_paths,S,#{}),
    Pids=maps:values(Workers)++[Pid || #{media := Pid} <- maps:values(Paths),is_pid(Pid)],
    Connections=maps:with(Pids,maps:get(connections,S,#{})),
    Previous=published_connections(),
    Measurements=maps:get(measurements,S,#{}),
    ok=ba_published_state:publish(ba_audio_receiver_state,
        #{view => View,workers => Workers,connections => Connections,measurements => Measurements},
        {View,Connections,Measurements}),
    case lists:sort(Previous)=:=lists:sort(maps:values(Connections)) of
        true -> ok;
        false -> ba_published_state:notify(ba_media_topology)
    end,
    S;
publish(S) -> S.

active_broadcast(#{suspended := false,sources := #{<<"default-output">> := #{offer := #{paused := false,incarnation := Inc}}}}) -> Inc;
active_broadcast(_) -> undefined.

snapshot_view(S) ->
    Subs=maps:map(fun(_,R) -> maps:merge(maps:get(intent,R),maps:with([state,source_paused,error,mix_ready],R)) end,
                  maps:get(subscriptions,S)),
    Offers=[O#{device => Peer,source_key => Key} || {{Peer,Key},O} <- maps:to_list(maps:get(offers,S))],
    Providers=maps:get(providers,S),
    Inc=case active_broadcast(S) of undefined -> null;Active -> Active end,
    #{broadcast_incarnation => Inc,subscriptions => Subs,offers => Offers,publications => map_size(maps:get(sources,S)),
      providers => map_size(Providers),provider_status => [#{peer => P,source => element(1,ba_stream_routing:unwire(K))} || {P,K} <- maps:keys(Providers)],
      rejected => maps:get(rejected,S),suspended => maps:get(suspended,S),diagnostics => ba_diagnostics:view(S),
      input_paths => input_paths(S)}.

input_paths(S) ->
    [#{ssrc => Ssrc,conn => Conn,peer => Peer,path => Path} ||
        {Pid,{Ssrc,Conn,{Peer,Wire,_},_}} <- maps:to_list(maps:get(route_inputs,S,#{})),
        {receiver,_,#{intent := #{device := Origin},incarnation := Inc}} <- [transport(Pid,S)],
        {Key,_} <- [ba_stream_routing:unwire(Wire)],
        Known <- [maps:get({Origin,Key,Inc},maps:get(peer_paths,S,#{}),#{})],
        Path <- [maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end)]].

%% Whether this Device may publish Key. Others' publications are trusted: a
%% Device on air acquired on_air first (PLAN 4d).
publication_allowed(Key) ->
    case membership() of
        {ok,#{local_permissions := Held}} -> ba_privileges:may_publish(Held,Key);
        _ -> false
    end.

%% The native engine is the only output: this Device needs its executable.
backend_missing(_) -> not ba_audio_engine:available().
disable_output(#{media := P}) when is_pid(P) -> native_output(P,{output,pause});
disable_output(_) -> ok.

%% Sent, not awaited: the worker passes it to the engine in its own time.
native_output(P,Command) -> gen_server:cast(P,Command),ok.

missing_backend_reason(_) -> native_backend_unavailable.

%% ---- Neighbour feed discovery -----------------------------------------------------
set_fresh(Pid,Fresh,S) ->
    Subs=maps:get(subscriptions,S),
    Paths=maps:get(audio_paths,S,#{}),
    {NextSubs,Hit1}=mark_fresh(Pid,Fresh,Subs),
    {NextPaths,Hit2}=mark_fresh(Pid,Fresh,Paths),
    S1=S#{subscriptions := NextSubs,audio_paths => NextPaths},
    case Fresh of
        true ->
            Hits=Hit1++Hit2,
            S2=lists:foldl(fun({Origin,Key,Inc},Acc) -> notify_seekers({Origin,Key,Inc},Key,Acc) end,S1,Hits),
            Pending=maps:get(pending_listeners,S2,#{}),
            case map_size(Pending) of
                0 -> S2;
                _ ->
                    Next=lists:foldl(fun({{Peer,Key},V},Acc) -> admit(Peer,Key,V,Acc) end,
                        S2,maps:to_list(Pending)),
                    schedule_pending_listeners(Next)
            end;
        %% Freshness belongs to the whole SSRC, including repairs. Only
        %% input_stalled identifies which connection needs replacement.
        false -> S1
    end.

mark_fresh(Pid,Fresh,Map) ->
    maps:fold(fun(K,#{media := P,intent := #{device := Origin,source_key := Key},incarnation := Inc}=R,{Acc,Hits}) when P=:=Pid ->
            {Acc#{K => R#{fresh => Fresh}},[{Origin,Key,Inc}|Hits]};
        (K,R,{Acc,Hits}) -> {Acc#{K => R},Hits}
    end,{#{},[]},Map).

sought(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"search">> := Search,<<"depth">> := Depth},S) ->
    {Key,_}=ba_stream_routing:unwire(Wire),
    Pub={Origin,Key,Inc},
    HasContract=maps:is_key({publish,Peer,Key},maps:get(contracts,S,#{})),
    HasCap=map_size(maps:get(providers,S,#{}))<16,
    case {provider_source(Key,Inc,S),HasContract,HasCap} of
        {{ok,_},true,true} ->
            notify_seekers(Pub,Key,add_seeker(Pub,Peer,Search,S));
        {_,true,true} ->
            _=ba_stream_routing:send(Peer,<<"feed:",(ba_stream_routing:wire(Key,Inc))/binary>>,fun() -> ba_stream_format:feed(Origin,Inc,Search,capacity,[]) end),
            S1=add_seeker(Pub,Peer,Search,S),
            forward_seek(Peer,Pub,Key,Search,Depth,S1);
        _ ->
            forward_seek(Peer,Pub,Key,Search,Depth,S)
    end.

forward_seek(From,Pub,_Key,Search,Depth,S) when Depth<?MAX_SEARCH_DEPTH ->
    Seen=maps:get(seen_searches,S,#{}),
    case maps:is_key(Search,Seen) of
        true -> S;
        false ->
            S1=remember_search(Search,S),
            Peers=case membership() of {ok,#{neighbours := Ns}} -> Ns;_ -> [] end,
            Targets=search_targets(From,Pub,Peers),
            case Targets of
                [] -> S1;
                _ ->
                    Searches=maps:get(searches,S1,#{}),
                    case maps:is_key(Pub,Searches) of
                        true -> S1;
                        false -> queue(put_search(Pub,Search,Depth+1,Targets,S1))
                    end
            end
    end;
forward_seek(_,_,_,_,_,S) -> S.

fed(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"status">> := Status}=V,S) ->
    {Key,_}=ba_stream_routing:unwire(Wire),
    Pub={Origin,Key,Inc},
    Path=maps:get(<<"path">>,V,case Peer=:=Origin of true -> [Origin];false -> [] end),
    Paths=maps:get(peer_paths,S,#{}),
    Known=maps:get(Pub,Paths,#{}),
    Confirmed=maps:get(confirmed_feeds,S,#{}),List=maps:get(Pub,Confirmed,[]),
    Usable=ba_stream_format:feed_status(Status)=:=confirmed andalso valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)),
    Peers=case Usable of true -> List++[Peer || not lists:member(Peer,List)];false -> lists:delete(Peer,List) end,
    Updated=case Peers of [] -> maps:remove(Pub,Confirmed);_ -> Confirmed#{Pub => Peers} end,
    S#{peer_paths => Paths#{Pub => Known#{Peer => Path}},confirmed_feeds => Updated}.

%% Path vectors are bounded signalling metadata. A held backup must already
%% have a source path which does not include this receiver.
valid_path(Origin,Peer,[Origin|_]=Path,Self) ->
    length(Path)=<8 andalso lists:last(Path)=:=Peer andalso
        length(Path)=:=length(lists:usort(Path)) andalso not lists:member(Self,Path);
valid_path(_,_,_,_) -> false.
path_usable({Origin,_,_}=Pub,Peer,S) ->
    Known=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
    Path=maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end),
    valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)).

local_id() -> {Pub,_}=ba_authentication:identity(),binary:encode_hex(Pub).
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
                    maps:values(maps:get(audio_paths,S,#{})),I=:=Inc,O=:=Origin,K=:=Key],
            Candidates=[Path++[Self] || {Worker,{Ssrc,Conn,{Peer,K,_},_}} <- maps:to_list(maps:get(route_inputs,S,#{})),
                K=:=ba_stream_routing:wire(Key,Inc),lists:member(Worker,Fresh),Primary(Ssrc)=:=Conn,
                Path <- [maps:get(Peer,Paths,[])],valid_path(Origin,Peer,Path,Self),length(Path)<8],
            case Candidates of [First|_] -> First;[] -> [] end
    end.

refresh_feed_paths(#{self_id := Self,subscriptions := Subs,sources := Sources}=S) ->
    Pubs=lists:usort([{O,K,I} || #{intent := #{device := O,source_key := K},incarnation := I} <- maps:values(Subs)]++
                    [{Self,K,I} || {K,#{offer := #{incarnation := I}}} <- maps:to_list(Sources)]),
    Current=maps:from_list([{Pub,source_path(Pub,S)} || Pub <- Pubs]),
    Old=maps:get(local_paths,S,#{}),
    Changed=[{Pub,Path} || {Pub,Path} <- maps:to_list(Current),maps:get(Pub,Old,[]) =/= Path],
    lists:foldl(fun({{Origin,Key,Inc}=Pub,Path},Acc) ->
        [send_feed(Peer,Pub,fresh(),Path) || {{Peer,K},#{listen := #{<<"incarnation">> := I}}} <-
            maps:to_list(maps:get(providers,Acc,#{})),K=:=ba_stream_routing:wire(Key,Inc),I=:=Inc],
        notify_seekers({Origin,Key,Inc},Key,Acc)
    end,S#{local_paths => Current},Changed);
refresh_feed_paths(S) -> S.

send_feed(Peer,{Origin,Key,Inc},Search,Path) ->
    Status=case Path=/=[] andalso not lists:member(Peer,Path) of true -> confirmed;false -> capacity end,
    ba_stream_routing:send(Peer,<<"feed:",(ba_stream_routing:wire(Key,Inc))/binary>>,
        fun() -> ba_stream_format:feed(Origin,Inc,Search,Status,Path) end).

ensure_search({Origin,_,_}=Pub,Neighbours,S) ->
    Peers=case lists:member(Origin,Neighbours) of
        true -> [Origin|lists:delete(Origin,Neighbours)];
        false -> Neighbours
    end,
    Searches=maps:get(searches,S,#{}),Now=now_ms(),
    case maps:get(Pub,Searches,undefined) of
        #{depth := 0,pending := Pending,next := NextAt}=R ->
            %% Keep the pacing deadline when peers arrive or confirm a feed.
            Unsent=[P || P <- Pending,lists:member(P,Peers)]++((Peers--Pending)--maps:get(sent,R)),
            case {Unsent,Peers,maps:get(retry,R,Now)} of
                {[],[_|_],At} when is_integer(NextAt),At=<Now ->
                    Search=fresh(),
                    Next=put_search(Pub,Search,0,Peers,S),
                    remember_search(Search,Next);
                {[],[],_} ->
                    S#{searches => Searches#{Pub := maps:remove(retry,R#{pending := []})}};
                _ -> S#{searches => Searches#{Pub := R#{pending := Unsent}}}
            end;
        _ when Peers=:=[] -> S;
        _ ->
            Search=fresh(),
            put_search(Pub,Search,0,Peers,remember_search(Search,S))
    end.

put_search(Pub,Search,Depth,Peers,S) ->
    Searches=maps:get(searches,S,#{}),
    Next=maps:get(next,maps:get(Pub,Searches,#{}),now_ms()),
    S#{searches => Searches#{Pub => #{id => Search,depth => Depth,pending => Peers,sent => [],next => Next}}}.

send_due_seeks(#{searches := Searches,subscriptions := Subs}=S,Now) ->
    Peers=case membership() of {ok,#{neighbours := Ns}} -> Ns;_ -> [] end,
    Live=maps:from_keys([{Origin,Key,Inc} ||
        #{intent := #{device := Origin,source_key := Key},incarnation := Inc} <- maps:values(Subs)],true),
    Active=maps:filter(fun(Pub,#{depth := Depth}) -> Depth>0 orelse maps:is_key(Pub,Live) end,Searches),
    S#{searches := maps:map(fun({Origin,Key,Inc},R) ->
        case R of
            #{id := Search,depth := Depth,pending := Pending,sent := Sent,next := At} when is_integer(At),At=<Now ->
                case [P || P <- Pending,lists:member(P,Peers)] of
                    [Peer|Rest] ->
                        Ref=make_ref(),
                        ba_gossip:direct(Peer,<<"seek:",(ba_stream_routing:wire(Key,Inc))/binary>>,ba_stream_format:seek(Origin,Inc,Search,Depth),
                            {{Origin,Key,Inc},Ref}),
                        %% Pace from processing, so a busy gossip mailbox cannot release a burst.
                        maps:remove(retry,R#{pending := Rest,sent := [Peer|Sent],next := {awaiting,Ref}});
                    [] -> R#{pending := []}
                end;
            _ -> R
        end
    end,Active)};
send_due_seeks(S,_) -> S.

search_targets(Exclude,{Origin,_,_},Peers) ->
    lists:sublist([P || P <- Peers,P=/=Exclude,P=/=Origin],?SEARCH_FANOUT).

confirmed_for({Origin,_,_}=Pub,Peers,S) ->
    List=[P || P <- maps:get(Pub,maps:get(confirmed_feeds,S,#{}),[]),lists:member(P,Peers),path_usable(Pub,P,S)],
    case lists:member(Origin,List) of true -> [Origin|lists:delete(Origin,List)];false -> List end.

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

notify_seekers(Pub,_Key,S) ->
    Seekers=maps:get(pending_seekers,S,#{}),
    Waiting=maps:get(Pub,Seekers,#{}),Path=source_path(Pub,S),
    Remaining=maps:filter(fun(Peer,Search) ->
        case Path=/=[] andalso not lists:member(Peer,Path) of
            true -> send_feed(Peer,Pub,Search,Path),false;
            false -> true
        end
    end,Waiting),
    case map_size(Remaining) of
        0 -> S#{pending_seekers => maps:remove(Pub,Seekers)};
        _ -> S#{pending_seekers => Seekers#{Pub => Remaining}}
    end.

remember_search(Search,S) ->
    Seen=maps:get(seen_searches,S,#{}),
    Trimmed=case map_size(Seen)>=?MAX_SEEN_SEARCHES of
        true -> maps:from_list(lists:sublist(maps:to_list(Seen),?MAX_SEEN_SEARCHES div 2));
        false -> Seen
    end,
    S#{seen_searches => Trimmed#{Search => true}}.
