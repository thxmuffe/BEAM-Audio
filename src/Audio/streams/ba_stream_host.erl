%% The stream host: one process per Session that holds the state of this
%% Device's streams and serves the rest of the Device. It receives every
%% message about streams and hands the work to two parts:
%%   ba_stream_builder   sets up and tears down streams and connections;
%%   ba_stream_routing decides which connections a stream should have:
%%                       searching through neighbours, choosing, retrying,
%%                       promoting a standby. It calls the builder.
%% Calls go one way: host -> routing -> builder, and host -> builder.
%% Media is the native engine only; audio never passes through this process.
%%
%% Here: the public calls, the message dispatch, publications (this Device's
%% sources and others' offers, with their lapses), contracts, the published
%% view and the work timer. A connection is one stream from one neighbour:
%% a subscription's playing connection, or a held standby (`standbys`).
-module(ba_stream_host).
-behaviour(gen_server).
-export([may_publish/2,start_link/0,on_air_offers/1,broadcast_announced/1,published_snapshot/0,published_carriers/0,published_connections/0,published_measurements/0,diagnostic_snapshot/0,subscribe/3,stop/0,stop/1,
         playback/2,set_contract/5,clear_contract/3,register_source/1,carry/1,forget/1,
         broadcast_incarnation/0,keep_output/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-define(BLOCKED_RETRY_MS,250).
-define(MEASUREMENT_HISTORY,16).
start_link() -> gen_server:start_link(swarm_scope:registration(?MODULE),?MODULE,[],[]).
%% The Devices this one hears on air: unpaused offers of the Session's broadcast.
on_air_offers(Audio) ->
    Broadcast=ba_stream_payload:broadcast_source(),
    lists:usort([D || #{source_key := K,paused := false,device := D} <- maps:get(offers,Audio,[]),K=:=Broadcast]).

broadcast_announced(Recent) ->
    Topic = <<"publication:",(ba_stream_payload:broadcast_source())/binary>>,
    Offers=swarm_gossip:values(Topic),
    lists:any(fun(D) ->
        case maps:get(D,Offers,undefined) of
            #{<<"offer">> := #{<<"paused">> := false}} -> not swarm_gossip:lapsed(D,Topic);
            _ -> false
        end
    end,Recent).

%% Which stream carries each Broadcast heard in this Session; stays in this VM.
published_carriers() -> maps:get(carriers,swarm_published_state:get(ba_stream_host_state,[],#{}),#{}).
published_snapshot() ->
    swarm_published_state:get(ba_stream_host_state,[view],#{}).

%% Topology reads never wait behind a worker's native engine commands.
published_connections() ->
    maps:values(swarm_published_state:get(ba_stream_host_state,[connections],#{})).

%% Recent measurements, newest first, e.g. speaker_start_ms: time from the
%% first start_speaker attempt to an open speaker. Graph nodes carry these.
published_measurements() ->
    swarm_published_state:get(ba_stream_host_state,[measurements],#{}).

%% Explicit diagnostics sample workers from the requesting process. The
%% host remains free to handle negotiation and hardware control.
diagnostic_snapshot() ->
    case swarm_published_state:read(ba_stream_host_state) of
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
%% The Broadcasts this Device brings into this Session as a Bridge (ba_stream_bridge).
carry(Wanted) -> call({carry,Wanted}).
%% Drop a subscription that has no stream; what it left playing plays out.
forget(Id) -> call({forget,Id}).
broadcast_incarnation() ->
    case swarm_scope:whereis(?MODULE) of
        undefined -> undefined;
        Pid -> gen_server:call(Pid,broadcast_incarnation)
    end.
%% The speaker is on in a live Session: keep the output open between streams.
keep_output(Keep) when is_boolean(Keep) ->
    case swarm_scope:whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid,{keep_output,Keep})
    end.
%% The host runs once streams have started; the payload too, to carry them.
call(Request) ->
    maybe
        ok ?= ba_streams_sup:ensure_started(),
        ok ?= ba_stream_builder:media_ready(),
        gen_server:call(swarm_scope:ref(?MODULE),Request,10000)
    end.
init([]) ->
    %% At a Session's orderly end its sources stop first: their 'DOWN' messages
    %% are handled before the supervisor's stop, so each is promised off air.
    %% A crash promises nothing; its old promise comes back in the replay below
    %% and is taken back then (on_info publication).
    process_flag(trap_exit,true),
    Items = ba_subscription:load(),
    %% A restarted host can have missed publications already in gossip.
    swarm_gossip:replay(<<"publication:">>),
    _=swarm_published_state:open(ba_stream_host_state),
    _=swarm_link_use:open(),
    _=swarm_published_state:subscribe(clock_ready),
    _=swarm_published_state:subscribe(silence),
    _=swarm_published_state:subscribe(network_changed),
    _=swarm_published_state:subscribe(neighbours_changed),
    {ok,publish(queue(#{self_id => local_id(),sources => #{},offers => #{},subscriptions => maps:map(fun(_,I) -> waiting(I) end,Items),
          providers => #{},publications => #{},lapses => #{},contracts => #{},
          suspended => false,resume_after => undefined,rejected => 0,publishing => true}))}.
waiting(I) -> #{intent => I,state => waiting_for_source,media => undefined,retry_at => now_ms()}.
%% The stream lane asks after each record: answered once it was handled here.
handle_call(gossip_taken,_,S) -> {reply,ok,S};
handle_call(Request,From,S) ->
    {reply,Reply,Next}=on_call(Request,From,S),
    {reply,Reply,changed(S,Next)}.

%% A path notification is a discovery hint, not proof that authenticated media
%% or the reference clock failed. Their own checks fence real failures.
%% Restarting acquisition here creates repeated audio bursts.
handle_info({published_state,_,neighbours_changed,_},S) -> {noreply,queue(S)};
handle_info({published_state,_,network_changed,_},S) -> ba_stream_builder:network_changed(),{noreply,S};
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
    Next=ba_stream_routing:refresh_feed_paths(Next0),
    %% Publish before waking automation: its first read must see this change.
    [publish(Next) || S=/=Next],
    notify(S,Next),
    Keys=[offers,subscriptions,contracts,sources,suspended,lapses,standbys,confirmed_feeds,peer_paths,discovery],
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
        false ->
            %% This Device's other Sessions decide by these too (ba_stream_bridge).
            case shared_view(S)=:=shared_view(Next) of
                true -> swarm_published_state:notify(audio_input_changed);
                false -> swarm_published_state:notify_all(audio_input_changed)
            end
    end.
shared_view(#{offers := Offers}=S) -> {maps:map(fun(_,O) -> maps:with([incarnation,paused],O) end,Offers),carriers(S)}.
%% The stream each playing subscription receives, and whether its audio is current.
carriers(#{subscriptions := Subs}) ->
    #{{D,K} => {Pid,maps:get(fresh,R,false)} ||
        _ := #{state := active,media := Pid,intent := #{device := D,source_key := K}}=R <- Subs,is_pid(Pid)}.

%% Ignore retries, transport counters and timing: report only what automation uses.
automation_view(#{sources := Sources,subscriptions := Subs}=S) ->
    {maps:keys(Sources),shared_view(S),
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
on_call({carry,Wanted},_,S) -> {reply,ok,carried(Wanted,S)};
on_call({forget,Id},_,#{subscriptions := Items}=S) ->
    {reply,ok,case Items of
        #{Id := #{media := undefined}} -> persist(S#{subscriptions := maps:remove(Id,Items)});
        _ -> S
    end};
on_call({contract,Direction,Peer,Key,Id,Revision},_,#{contracts := Contracts} = S) ->
    try
        true = Direction=:=publish orelse Direction=:=subscribe,
        true = swarm_hex:valid(Peer,64),true = swarm_hex:valid(Id,32),
        true = is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128,
        true = swarm_json:count(Revision) andalso Revision>0,
        ContractKey = {Direction,Peer,Key},
        true = maps:is_key(ContractKey,Contracts) orelse map_size(Contracts)<32,
        Contract = #{id => Id,revision => Revision},
        case maps:get(ContractKey,Contracts,undefined) of
            Contract -> {reply,ok,S};
            #{id := Id,revision := Old} when Revision<Old -> {reply,{error,stale_contract},S};
            _ -> Next = ba_stream_builder:contract_ended(ContractKey,S),
                 {reply,ok,Next#{contracts := Contracts#{ContractKey => Contract}}}
        end
    catch _:_ -> {reply,{error,invalid_contract},S} end;
on_call({clear_contract,Direction,Peer,Key},_,S) when Direction=:=publish;Direction=:=subscribe ->
    C = {Direction,Peer,Key},Next = ba_stream_builder:contract_ended(C,S),
    {reply,ok,Next#{contracts := maps:remove(C,maps:get(contracts,S))}};
on_call({subscribe,Peer,Key,channel},_,#{subscriptions := Items,offers := Offers} = S) when map_size(Items)<16 ->
    Existing = lists:any(fun(R) -> I = maps:get(intent,R),maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key end,maps:values(Items)),
    case {Existing,maps:find({Peer,Key},Offers),session()} of
        {false,{ok,O},{ok,Session}} ->
            I = ba_subscription:new(Session,Peer,O,channel),Id = maps:get(id,I),
            ba_stream_history:event(subscribe,offer_available,#{origin => Peer,subscription => Id}),
            Next = persist(S#{subscriptions := Items#{Id => waiting(I)}}),
            {reply,{ok,Id},ba_stream_routing:restore_one(Id,Next)};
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
            case ba_stream_builder:playback(R,Playing) of
                {ok,NextR} -> {reply,ok,persist(S#{subscriptions := Items#{Id := NextR#{intent := I#{playing := Playing}}}})};
                Error -> {reply,Error,S}
            end;
        error -> {reply,{error,unknown_subscription},S}
    end;
on_call(suspend,_,S) -> {reply,ok,ba_stream_builder:disconnect_all(S#{suspended := true})};
on_call(resume,_,S) ->
    After=erlang:monotonic_time(nanosecond),
    resync_clock(resume),
    {reply,ok,queue(ba_stream_builder:disconnect_all(S#{suspended := false,resume_after := After}))};
on_call(_,_,S) -> {reply,{error,unsupported_request},S}.
handle_cast({keep_output,Keep},S) -> {noreply,ba_stream_builder:hold_output(S#{keep => Keep})};
handle_cast(_,S) -> {noreply,S}.
%% Close receivers (including standby paths) now, without waiting for the
%% sender's withdrawal. A renewal of the same capture must not restart it.
on_info({published_state,_,silence,Target},#{publications := Known}=S0) ->
    S=silence_carried(Target,S0),
    Next=maps:fold(fun
        ({_,Key}=Ref,#{<<"offer">> := #{<<"incarnation">> := Inc}}=Body,Acc)
                when Target=:= <<"all">>;Target=:= <<"microphones">>,Key=:= <<"microphone">>;
                     Target=:= <<"broadcasts">>,Key=/= <<"microphone">> ->
            Pubs=maps:get(publications,Acc),
            remove_offer(Ref,Acc#{publications := Pubs#{Ref := Body#{silenced => Inc}}});
        (_,_,Acc) -> Acc
    end,S,Known),
    {noreply,Next};
%% This Device's own promise from an earlier run, killed while on air: without
%% that source now, it says off air. Otherwise every Device shows it on air.
on_info({publication,Self,#{<<"source">> := Key,<<"offer">> := Offer}},#{self_id := Self,sources := Sources}=S) ->
    {noreply,case Offer=:=null orelse maps:is_key(Key,Sources) of
        true -> S;
        false -> announce_publication(Key,S)
    end};
on_info({publication,Peer,Body},S) -> {noreply,receive_publication(Peer,Body,S)};
%% A Device could not open this Device's stream from Key: still on air, the
%% promise stands again; otherwise this Device says off air.
on_info({not_kept,Key,Seen},#{sources := Sources}=S) ->
    case maps:is_key(Key,Sources) of
        true -> swarm_gossip:renew(<<"publication:",Key/binary>>,Seen),{noreply,S};
        false -> {noreply,announce_publication(Key,S)}
    end;
on_info({publication_observed,Peer,Key},S) ->
    {noreply,publication_lapse({Peer,Key},S)};
on_info(payload_ready,S) -> {noreply,queue(ba_stream_routing:reset(S))};
on_info({media_input,Pid,Ssrc,Conn,Peer},S) ->
    case ba_stream_builder:connection_of(Pid,S) of
        {receiver,_,#{intent := #{source_key := Key},attempt := Attempt}=R} ->
            Target={Peer,ba_stream_format:wire(Key,maps:get(incarnation,R,<<>>)),Attempt},
            ba_stream_history:path(input_registered,media_input,R,#{ssrc => Ssrc,conn => Conn,
                held => maps:get(initially_held,R,false)}),
            case maps:find(initially_held,R) of
                {ok,Held} -> {noreply,ba_stream_routing:track(Pid,Ssrc,Conn,Target,Held,S)};
                error -> {noreply,ba_stream_routing:track(Pid,Ssrc,Conn,Target,S)}
            end;
        _ -> {noreply,S}
    end;
on_info({media_input_closed,Pid},S) -> {noreply,ba_stream_routing:remove(Pid,S)};
on_info({media_tail,Ssrc,Owner},S) -> {noreply,ba_stream_builder:keep_tail(Ssrc,Owner,S)};
on_info({drop_tail,Tail},S) -> {noreply,ba_stream_builder:drop_tail(Tail,S)};
on_info({ba_audio_engine,Engine,#{event := <<"duplicate_observations">>,observations := Rows}},#{feeds := _}=S) ->
    case Engine=:=ba_stream_payload:engine() of
        true -> {noreply,ba_stream_routing:observe(Rows,S)};
        false -> {noreply,S}
    end;
on_info({ba_audio_engine,Engine,#{event := <<"input_stalled">>}=Event},S) ->
    {noreply,ba_stream_routing:check_stall(Engine,Event,S)};
on_info({verify_switch,Engine,Ssrc,Conn},S) ->
    {noreply,ba_stream_routing:verify_switch(Engine,Ssrc,Conn,S)};
on_info({recheck_stall,Engine,Event},S) ->
    {noreply,ba_stream_routing:check_stall(Engine,Event,S)};
on_info({ba_audio_engine,Engine,#{event := <<"input_source">>,ssrc := Ssrc,conn := Conn}},S) ->
    case Engine=:=ba_stream_payload:engine() of
        true ->
            Inputs=maps:get(active_inputs,S,#{}),
            ba_stream_history:event(source_selected,native_input,#{ssrc => Ssrc,conn => Conn,
                previous_conn => maps:get(Ssrc,Inputs,undefined)}),
            {noreply,S#{active_inputs => Inputs#{Ssrc => Conn}}};
        false -> {noreply,S}
    end;
on_info({media_fresh,Pid,Fresh},S) when is_boolean(Fresh) ->
    {noreply,ba_stream_routing:set_fresh(Pid,Fresh,S)};
on_info(probe_feeds,S) ->
    {noreply,ba_stream_routing:probe(S)};
on_info(retry_pending_listeners,S) ->
    {noreply,ba_stream_builder:admit_pending(maps:remove(pending_timer,S))};
on_info({published_state,_,clock_ready,_},#{lapses := Lapses}=S) ->
    %% Resume can change the relationship between UTC and monotonic time.
    {noreply,queue(lists:foldl(fun publication_lapse/2,S,maps:keys(Lapses)))};
on_info(response_time_ready,S) -> {noreply,queue(maps:remove(activity,S))};
on_info({gossip_processed,Search,At},S) -> {noreply,ba_stream_routing:searched(Search,At,S)};
%% A stream setup record addressed to this Device (swarm_gossip:direct/3); an
%% older one than already seen from that Device about that source is late.
on_info({stream_setup,Peer,Rev,{Kind,Key,V}},S) ->
    Seen=maps:get(seen,S,#{}),
    case Rev > maps:get({Peer,Kind,Key},Seen,0) of
        false -> {noreply,S};
        true ->
            Next=S#{seen => Seen#{{Peer,Kind,Key} => Rev}},
            {noreply,case Kind of
                listen -> ba_stream_builder:listened(Peer,Key,V,Next);
                stream ->
                    case ba_stream_builder:answered(Peer,Key,V,Next) of
                        {ok,Answered} -> Answered;
                        {refused,Id,From,Reason,Role,Closed} -> ba_stream_routing:refused(Id,From,Reason,Role,Closed)
                    end;
                flow ->
                    ba_stream_routing:received_flow(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                observation ->
                    ba_stream_routing:received_observation(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                seek -> ba_stream_routing:sought(Peer,Key,V,Next);
                feed -> ba_stream_routing:fed(Peer,Key,V,Next)
            end}
    end;
%% Workers push bounded topology changes; graph readers use the published copy.
on_info({media_connection,Pid,Info},S) -> {noreply,ba_stream_builder:connection_info(Pid,Info,S)};
%% The engine's endpoint for an attempt: the listener sends it, the
%% publisher answers with it.
on_info({media_signal,Pid,P},S) ->
    case ba_stream_builder:signal(Pid,P,S) of
        {ok,Next} -> {noreply,Next};
        unknown -> {noreply,reject(S)}
    end;
on_info({media_transport,Pid,open},S) ->
    case ba_stream_builder:connection_of(Pid,S) of
        {receiver,{path,Id,Peer},R} -> {noreply,ba_stream_routing:standby_opened(Id,Peer,R,S)};
        {receiver,Id,R} -> {noreply,ba_stream_builder:opened(Id,R,S)};
        {provider,_,_} -> {noreply,S};
        none -> {noreply,reject(S)}
    end;

on_info({publication_rebound,Pid,Offer},#{sources := Sources}=S) ->
    case [{K,E} || {K,#{pid := P}=E} <- maps:to_list(Sources),P=:=Pid] of
        [{Key,E}] ->
            Next=ba_stream_builder:close_providers_of(Key,publication_rebound,S),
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
on_info({retry_standby,Id,Peer},S) ->
    {noreply,queue(ba_stream_routing:retry_due(Id,Peer,S))};
on_info({'DOWN',Ref,process,Pid,Reason},S) ->
    Next = case ba_stream_builder:connection_of(Pid,S) of
        {receiver,{path,Id,Peer},_} -> ba_stream_routing:standby_down(Id,Peer,Reason,S);
        {receiver,Id,R} -> ba_stream_routing:connection_down(Id,R,Reason,S);
        {provider,Key,R} -> ba_stream_builder:provider_down(Key,R,Reason,S);
        none -> S
    end,
    Tracked=ba_stream_routing:remove(Pid,Next),
    OldSources = maps:get(sources,Tracked),
    Sources = maps:filtermap(fun
        (_,#{monitor := M}) when M=/=Ref -> true;
        %% A Bridge's stream moved or was lost, not taken off air: the offer
        %% stands until the Worker says which stream feeds it now.
        (_,#{bridged := true}=E) -> swarm_published_state:notify(audio_input_changed),{true,E#{pid := undefined}};
        (_,_) -> false
    end,OldSources),
    Updated=Tracked#{sources := Sources,connections => maps:remove(Pid,maps:get(connections,Tracked,#{}))},
    {noreply,lists:foldl(fun announce_publication/2,Updated,maps:keys(OldSources)--maps:keys(Sources))};
on_info({media_measurement,Name,Value},S) when is_atom(Name),is_integer(Value),Value>=0 ->
    Entry=#{at_ms => erlang:system_time(millisecond),value => Value},
    {noreply,S#{measurements => maps:update_with(Name,fun(History) ->
        lists:sublist([Entry|History],?MEASUREMENT_HISTORY)
    end,[Entry],maps:get(measurements,S,#{}))}};
on_info(Message,#{stall_checks := _}=S) ->
    {noreply,ba_stream_routing:stall_reply(Message,S)};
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
    Recovered=ba_stream_routing:restore_due(Now,ba_stream_builder:resend(Checked)),
    Routed=ba_stream_routing:send_due_seeks(ba_stream_routing:sync_neighbours(Recovered),Now),
    schedule(ba_stream_builder:hold_output(report_activity(Routed))).

schedule(#{subscriptions := Subs,lapses := Lapses}=S) ->
    Resends=[At || #{resend_at := At,media := P}=R <- maps:values(Subs)++maps:values(maps:get(standbys,S,#{})),
                   is_pid(P),not is_map_key(answer,R)],
    Expiries=[At || At <- maps:values(Lapses),is_integer(At)],
    Now=now_ms(),
    %% A past-due restore that did not start is waiting for a prerequisite
    %% (e.g. a custom clock adapter without a readiness event).
    Retries=[case At=<Now of true -> Now+?BLOCKED_RETRY_MS;false -> At end || {_,At} <- ba_stream_routing:restores(S)],
    Seeks=swarm_route_search:deadlines(maps:get(discovery,S,#{})),
    case Resends++Expiries++Retries++Seeks of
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
%% A publisher's promise about one of its sources: on air with an offer, or
%% off air (null). It stays in force until the publisher promises otherwise;
%% gossip hands over only newer revisions, so the newest one wins here too.
receive_publication(Peer,#{<<"source">> := Key,<<"revision">> := Rev}=Body,#{publications := Known}=S) ->
    Ref={Peer,Key},
    case Rev>maps:get(<<"revision">>,maps:get(Ref,Known,#{}),0) of
        false -> S;
        true ->
            Previous=maps:get(Ref,Known,#{}),
            case maps:get(<<"offer">>,Body) of
                null -> ba_stream_history:event(publication_received,off_air,#{origin => Peer,revision => Rev});
                #{<<"incarnation">> := Published} ->
                    heard_on_air(),
                    ba_stream_history:event(publication_received,on_air,#{origin => Peer,revision => Rev,incarnation => Published})
            end,
            Publication=case {maps:find(silenced,Previous),maps:get(<<"offer">>,Body)} of
                {{ok,Inc},#{<<"incarnation">> := Inc}} -> Body#{silenced => Inc};
                _ -> Body
            end,
            Next=S#{publications := Known#{Ref => Publication}},
            follow_pause(Ref,offer(Ref,update_lapse(Ref,Next)))
    end.

%% As a Bridge, this Device offers these streams of its other Sessions here. A
%% stream is offered once it is received; a pause in it does not withdraw it.
carried(Wanted0,#{sources := Sources}=S) ->
    Silenced=maps:get(silenced_carried,S,[]),
    Wanted=maps:filter(fun(Key,#{origin := Origin,fresh := Fresh,offer := #{incarnation := Inc}}) ->
        publication_allowed(Key) andalso not swarm_exclusions:blocked(Origin) andalso not lists:member(Inc,Silenced)
            andalso (Fresh orelse maps:is_key(Key,Sources))
    end,Wanted0),
    Gone=[Key || {Key,#{bridged := true}} <- maps:to_list(Sources),not maps:is_key(Key,Wanted)],
    maps:fold(fun carry_one/3,lists:foldl(fun uncarry/2,S,Gone),Wanted).
carry_one(Key,#{media := Pid,offer := Offer0},#{sources := Sources}=S) ->
    Offer=Offer0#{source_key => Key},
    Old=maps:get(Key,Sources,#{}),
    Entry=case Old of
        #{pid := Pid} -> Old#{offer := Offer};
        _ ->
            [demonitor(M,[flush]) || #{monitor := M} <- [Old]],
            #{pid => Pid,monitor => case Pid of undefined -> undefined;_ -> monitor(process,Pid) end,offer => Offer,bridged => true}
    end,
    Next=S#{sources := Sources#{Key => Entry}},
    case maps:get(offer,Old,undefined) of
        Offer -> Next;
        #{incarnation := Inc} when Inc=/=map_get(incarnation,Offer) ->
            announce_publication(Key,ba_stream_builder:close_providers_of(Key,publication_rebound,Next));
        _ -> announce_publication(Key,Next)
    end.
uncarry(Key,#{sources := Sources}=S) ->
    #{Key := #{monitor := M}}=Sources,
    [demonitor(M,[flush]) || M=/=undefined],
    announce_publication(Key,ba_stream_builder:close_providers_of(Key,withdrawn,S#{sources := maps:remove(Key,Sources)})).
%% Session audio was stopped here: that Broadcast does not come back over this Bridge.
silence_carried(Target,#{sources := Sources}=S) when Target=:= <<"all">>;Target=:= <<"broadcasts">> ->
    Carried=[{Key,Inc} || {Key,#{bridged := true,offer := #{incarnation := Inc}}} <- maps:to_list(Sources)],
    Next=S#{silenced_carried => lists:sublist([Inc || {_,Inc} <- Carried]++maps:get(silenced_carried,S,[]),32)},
    lists:foldl(fun({Key,_},Acc) -> uncarry(Key,Acc) end,Next,Carried);
silence_carried(_,S) -> S.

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
follow_pause({Peer,Key}=Ref,#{offers := Offers}=S) ->
    case maps:find(Ref,Offers) of
        {ok,#{paused := B}} ->
            ba_stream_builder:follow_pause(Peer,Key,B,S);
        error -> S
    end.
allowed({Peer,_}=Ref,#{publications := Known,lapses := Lapses}) ->
    #{<<"offer">> := Wire}=maps:get(Ref,Known),
    Wire=/=null andalso not is_map_key(silenced,maps:get(Ref,Known)) andalso not swarm_exclusions:blocked(Peer) andalso maps:get(Ref,Lapses,undefined)=/=lapsed.

%% ---- Lapsed promises (swarm_gossip) --------------------------------------------
%% Subscribers say whether a publication was kept (ba_stream_builder:kept/2).
%% A publication that lapsed (unanswered "not kept") loses its offer here:
%% streams close and retries stop until the publisher promises again.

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
            swarm_gossip:lapse_delay(Peer,<<"publication:",Key/binary>>,Rev);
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

%% A publisher that went off air is silent at once. A lapsed promise only means
%% it cannot be heard from: what arrived still plays.
remove_offer({Peer,Key}=Ref,#{publications := Known,lapses := Lapses}=S0) ->
    Lost=maps:get(Ref,Lapses,undefined)=:=lapsed andalso maps:get(<<"offer">>,maps:get(Ref,Known,#{}),null)=/=null,
    #{offers := Offers}=S=case Lost of true -> S0;false -> ba_stream_builder:silence(Peer,Key,S0) end,
    case maps:is_key(Ref,Offers) of
        true -> ba_stream_builder:contract_ended({subscribe,Peer,Key},S#{offers := maps:remove(Ref,Offers)});
        false -> S
    end.

announce_publication(Key,#{sources := Sources}=S) ->
    Wire=case maps:find(Key,Sources) of
        {ok,#{offer := Offer}} -> ba_stream_format:offer(Key,maps:get(incarnation,Offer),Offer);
        error -> null
    end,
    Wire=:=null orelse heard_on_air(),
    %% refresh_levels is always false: meters are no longer gossiped. The field
    %% stays because older Devices require it in a publication.
    swarm_gossip:promise(<<"publication:",Key/binary>>,#{<<"offer">> => Wire,<<"refresh_levels">> => false}),
    S.

%% For ordering this Device's Session list.
heard_on_air() ->
    case session() of {ok,Session} -> swarm_saved_sessions:on_air(Session);_ -> ok end.
session() ->
    try swarm_membership:current() of
        {ok,#{session := Session}} -> {ok,Session};
        _ -> {error,unavailable}
    catch exit:_ -> {error,unavailable} end.
membership() -> try swarm_membership:current() catch exit:_ -> {error,unavailable} end.
unsubscribe(Id,S) ->
    case maps:is_key(Id,maps:get(subscriptions,S)) of
        true ->
            ba_stream_history:path(unsubscribe,stop,maps:get(Id,maps:get(subscriptions,S)),#{}),
            persist(ba_stream_builder:close_subscription(Id,S));
        false -> S
    end.
persist(S) ->
    ok = ba_subscription:save(maps:map(fun(_,R) -> maps:get(intent,R) end,maps:get(subscriptions,S))),S.
reject(S) -> swarm_diagnostics:count(invalid_control_or_attempt,S#{rejected := maps:get(rejected,S)+1}).
now_ms() -> erlang:monotonic_time(millisecond).
terminate(_,S) ->
    ba_stream_builder:stop_all(S),
    %% Leaving this Session: the others take over what this Device heard here.
    _=publish(S#{offers => #{},subscriptions => #{}}),
    swarm_published_state:notify_all(audio_input_changed).

format_status(Status) -> maps:map(fun(state,S) -> maps:with([suspended,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

resync_clock(Reason) ->
    Module = swarm_settings:app(audio_clock_adapter,swarm_clock),
    try case erlang:function_exported(Module,resync,1) of
        true -> Module:resync(Reason);false -> Module:resync()
    end catch _:_ -> unavailable end.

publish(#{publishing := true,subscriptions := Subs,providers := Providers}=S) ->
    Workers=maps:from_list([{{subscription,Id},Pid} || {Id,#{media := Pid}} <- maps:to_list(Subs),is_pid(Pid)]++
                           [{{provider,Id},Pid} || {Id,#{media := Pid}} <- maps:to_list(Providers),is_pid(Pid)]),
    View=snapshot_view(S),Carriers=carriers(S),
    Paths=maps:get(standbys,S,#{}),
    Pids=maps:values(Workers)++[Pid || #{media := Pid} <- maps:values(Paths),is_pid(Pid)],
    Connections=maps:with(Pids,maps:get(connections,S,#{})),
    Previous=published_connections(),
    Measurements=maps:get(measurements,S,#{}),
    ok=swarm_published_state:publish(ba_stream_host_state,
        #{view => View,workers => Workers,connections => Connections,measurements => Measurements,carriers => Carriers},
        {View,Connections,Measurements,Carriers}),
    swarm_link_use:publish(used_peers(S)),
    case lists:sort(Previous)=:=lists:sort(maps:values(Connections)) of
        true -> ok;
        false -> swarm_published_state:notify(ba_media_topology)
    end,
    S;
publish(S) -> S.

%% Whom streams come from, held spares included, and whom they go to.
used_peers(#{subscriptions := Subs,providers := Providers}=S) ->
    [ba_stream_builder:upstream(R) || #{media := Pid}=R <- maps:values(Subs),is_pid(Pid)]++
    [Peer || {_,Peer} <- maps:keys(maps:get(standbys,S,#{}))]++
    [Peer || {Peer,_} <- maps:keys(Providers)].

active_broadcast(#{suspended := false,sources := Sources}) ->
    case maps:get(ba_stream_payload:broadcast_source(),Sources,undefined) of
        #{offer := #{paused := false,incarnation := Inc}} -> Inc;
        _ -> undefined
    end;
active_broadcast(_) -> undefined.

snapshot_view(S) ->
    Ssrc=fun(#{answer := #{<<"ssrc">> := Id}}) -> #{ssrc => Id};(_) -> #{} end,
    Subs=maps:map(fun(_,R) -> maps:merge(maps:merge(maps:get(intent,R),Ssrc(R)),maps:with([state,source_paused,error,mix_ready],R)) end,
                  maps:get(subscriptions,S)),
    Offers=[O#{device => Peer,source_key => Key} || {{Peer,Key},O} <- maps:to_list(maps:get(offers,S))],
    Providers=maps:get(providers,S),
    Inc=case active_broadcast(S) of undefined -> null;Active -> Active end,
    #{broadcast_incarnation => Inc,subscriptions => Subs,offers => Offers,publications => map_size(maps:get(sources,S)),
      providers => map_size(Providers),provider_status => [#{peer => P,source => element(1,ba_stream_format:unwire(K))} || {P,K} <- maps:keys(Providers)],
      rejected => maps:get(rejected,S),suspended => maps:get(suspended,S),diagnostics => swarm_diagnostics:view(S),
      input_paths => input_paths(S),route_decisions => maps:get(route_decisions,S,#{})}.

input_paths(S) ->
    [#{ssrc => Ssrc,conn => Conn,peer => Peer,path => Path} ||
        {Pid,{Ssrc,Conn,{Peer,Wire,_},_}} <- maps:to_list(maps:get(route_inputs,S,#{})),
        {receiver,_,#{intent := #{device := Origin},incarnation := Inc}} <- [ba_stream_builder:connection_of(Pid,S)],
        {Key,_} <- [ba_stream_format:unwire(Wire)],
        Known <- [maps:get({Origin,Key,Inc},maps:get(peer_paths,S,#{}),#{})],
        Path <- [maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end)]].

%% The on-air right never substitutes for microphone consent.
may_publish(_,<<"microphone">>) -> true;
may_publish(Held,_) -> swarm_privileges:has(on_air,Held).

%% Whether this Device may publish Key. Others' publications are trusted: a
%% Device on air acquired on_air first (PLAN 4d).
publication_allowed(Key) ->
    case membership() of
        {ok,#{local_permissions := Held}} -> may_publish(Held,Key);
        _ -> false
    end.

local_id() -> swarm_authentication:device_id().
