%% The stream host: one process per Session that holds the state of this
%% Device's streams and serves the rest of the Device. It receives every
%% message about streams and hands the work to two parts:
%%   ba_stream_builder   sets up and tears down streams and connections;
%%   ba_stream_organizer decides which connections a stream should have:
%%                       searching through neighbours, choosing, retrying,
%%                       promoting a standby. It calls the builder.
%% Calls go one way: host -> organizer -> builder, and host -> builder.
%% Media is the native engine only; audio never passes through this process.
%%
%% Here: the public calls, the message dispatch, publications (this Device's
%% sources and others' offers, with their lapses), contracts, the published
%% view and the work timer. A connection is one stream from one neighbour:
%% a subscription's playing connection, or a held standby (`audio_paths`).
-module(ba_stream_host).
-behaviour(gen_server).
-export([start_link/0,on_air_offers/1,published_snapshot/0,published_connections/0,published_measurements/0,diagnostic_snapshot/0,subscribe/3,stop/0,stop/1,
         playback/2,set_contract/5,clear_contract/3,register_source/1,
         suspend/0,resume/0,broadcast_incarnation/0,keep_output/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-define(BLOCKED_RETRY_MS,250).
-define(MEASUREMENT_HISTORY,16).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
%% The Devices this one hears on air: unpaused offers of the Session's broadcast.
on_air_offers(Audio) ->
    lists:usort([D || #{source_key := <<"default-output">>,paused := false,device := D} <- maps:get(offers,Audio,[])]).

published_snapshot() ->
    ba_published_state:get(ba_stream_host_state,[view],#{}).

%% Topology reads never wait behind a worker's native engine commands.
published_connections() ->
    maps:values(ba_published_state:get(ba_stream_host_state,[connections],#{})).

%% Recent measurements, newest first, e.g. speaker_start_ms: time from the
%% first start_speaker attempt to an open speaker. Graph nodes carry these.
published_measurements() ->
    ba_published_state:get(ba_stream_host_state,[measurements],#{}).

%% Explicit diagnostics sample workers from the requesting process. The
%% host remains free to handle negotiation and hardware control.
diagnostic_snapshot() ->
    case ba_published_state:read(ba_stream_host_state) of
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
    case ba_stream_builder:media_ready() of ok -> gen_server:call(ba_session_scope:ref(?MODULE),Request,10000);Error -> Error end.
init([]) ->
    %% At a Session's orderly end its sources stop first: their 'DOWN' messages
    %% are handled before the supervisor's stop, so each is promised off air.
    %% A crash promises nothing; on restart the saved settings decide again.
    process_flag(trap_exit,true),
    Items = ba_subscription:load(),
    %% A restarted host can have missed publications already in gossip.
    gen_server:cast(ba_session_scope:ref(ba_gossip),audio_publications),
    _=ba_published_state:open(ba_stream_host_state),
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
    Next=ba_stream_organizer:refresh_feed_paths(Next0),
    %% Publish before waking automation: its first read must see this change.
    [publish(Next) || S=/=Next],
    notify(S,Next),
    Keys=[offers,subscriptions,contracts,sources,suspended,lapses,audio_paths,confirmed_feeds,peer_paths,searches],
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
        false -> ba_published_state:notify(audio_input_changed)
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
            {reply,{ok,Id},ba_stream_organizer:restore_one(Id,Next)};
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
                {false,_,_} -> ba_stream_builder:disable_output(R),{ok,R#{mix_ready => false}};
                {true,active,false} -> {ok,ba_stream_builder:enable_output(R)};
                {true,active,true} -> {ok,R#{mix_ready => false}};
                _ -> {error,subscription_not_active}
            end,
            case Result of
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
%% A path notification is a discovery hint, not proof that authenticated media
%% or the reference clock failed. Their own checks fence real failures.
%% Restarting acquisition here creates repeated audio bursts.
handle_cast(network_changed,S) -> ba_stream_builder:network_changed(),{noreply,S};
handle_cast(neighbours_changed,S) -> {noreply,queue(S)};
handle_cast({keep_output,Keep},S) -> {noreply,ba_stream_builder:hold_output(S#{keep => Keep})};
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
on_info({ba_audio_engine,Engine,#{event := <<"input_stalled">>}=Event},S) ->
    {noreply,ba_stream_routing:check_stall(Engine,Event,S)};
on_info({recheck_stall,Engine,Event},S) ->
    {noreply,ba_stream_routing:check_stall(Engine,Event,S)};
on_info({ba_audio_engine,Engine,#{event := <<"input_source">>,ssrc := Ssrc,conn := Conn}},S) ->
    case Engine=:=ba_session_scope:whereis(ba_audio_engine) of
        true -> {noreply,S#{active_inputs => (maps:get(active_inputs,S,#{}))#{Ssrc => Conn}}};
        false -> {noreply,S}
    end;
on_info({audio_fresh,Pid,Fresh},S) when is_boolean(Fresh) ->
    {noreply,ba_stream_organizer:set_fresh(Pid,Fresh,S)};
on_info(probe_feeds,S) ->
    {noreply,ba_stream_routing:probe(S)};
on_info(retry_pending_listeners,S) ->
    {noreply,ba_stream_builder:admit_pending(maps:remove(pending_timer,S))};
on_info(audio_clock_ready,#{lapses := Lapses}=S) ->
    %% Resume can change the relationship between UTC and monotonic time.
    {noreply,queue(lists:foldl(fun publication_lapse/2,S,maps:keys(Lapses)))};
on_info(response_time_ready,S) -> {noreply,queue(maps:remove(activity,S))};
on_info({gossip_processed,Search,At},S) -> {noreply,ba_stream_organizer:searched(Search,At,S)};
%% A stream setup record addressed to this Device (ba_gossip:direct/3); an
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
                        {refused,Id,From,Reason,Role,Closed} -> ba_stream_organizer:refused(Id,From,Reason,Role,Closed)
                    end;
                flow ->
                    ba_stream_routing:received_flow(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                observation ->
                    ba_stream_routing:received_observation(Peer,Key,V,maps:get(providers,Next)),
                    Next;
                seek -> ba_stream_organizer:sought(Peer,Key,V,Next);
                feed -> ba_stream_organizer:fed(Peer,Key,V,Next)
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
        {receiver,Id,R} -> {noreply,ba_stream_builder:put_sub(Id,ba_stream_builder:listen(R,P),S)};
        {provider,Key,R} -> {noreply,S#{providers := (maps:get(providers,S))#{Key := ba_stream_builder:answer(Key,R,P)}}};
        none -> {noreply,reject(S)}
    end;
on_info({audio_transport,Pid,open},S) ->
    case transport(Pid,S) of
        {receiver,{path,Id,Peer},R} -> {noreply,ba_stream_organizer:standby_opened(Id,Peer,R,S)};
        {receiver,Id,R} -> {noreply,ba_stream_builder:opened(Id,R,S)};
        {provider,_,_} -> {noreply,S};
        none -> {noreply,reject(S)}
    end;

on_info({publication_rebound,Pid,Offer},#{sources := Sources}=S) ->
    case [{K,E} || {K,#{pid := P}=E} <- maps:to_list(Sources),P=:=Pid] of
        [{Key,E}] ->
            Next = lists:foldl(fun({{_,Source}=K,R},Acc) ->
                case element(1,ba_stream_routing:unwire(Source))=:=Key of
                    true -> ba_stream_builder:close_provider(K,R,publication_rebound,Acc);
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
    {noreply,queue(ba_stream_organizer:retry_due(Id,Peer,S))};
on_info({'DOWN',Ref,process,Pid,Reason},S) ->
    Next = case transport(Pid,S) of
        {receiver,{path,Id,Peer},_} -> ba_stream_organizer:standby_down(Id,Peer,Reason,S);
        {receiver,Id,R} -> ba_stream_organizer:connection_down(Id,R,Reason,S);
        {provider,Key,R} -> ba_stream_builder:provider_down(Key,R,Reason,S);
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
    Recovered=ba_stream_organizer:restore_due(Now,ba_stream_builder:resend(Checked)),
    Routed=ba_stream_organizer:send_due_seeks(ba_stream_organizer:sync_neighbours(Recovered),Now),
    schedule(ba_stream_builder:hold_output(report_activity(Routed))).

schedule(#{subscriptions := Subs,lapses := Lapses}=S) ->
    Resends=[At || #{resend_at := At,media := P}=R <- maps:values(Subs)++maps:values(maps:get(audio_paths,S,#{})),
                   is_pid(P),not is_map_key(answer,R)],
    Expiries=[At || At <- maps:values(Lapses),is_integer(At)],
    Now=now_ms(),
    %% A past-due restore that did not start is waiting for a prerequisite
    %% (e.g. a custom clock adapter without a readiness event).
    Retries=[case At=<Now of true -> Now+?BLOCKED_RETRY_MS;false -> At end || {_,At} <- ba_stream_organizer:restores(S)],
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
                    true -> _ = ba_stream_builder:disable_output(R),ba_stream_builder:start_playback(R#{source_paused => B,mix_ready => false});
                    false -> R
                end
            end,Subs)};
        error -> S
    end.
allowed({Peer,_}=Ref,#{publications := Known,lapses := Lapses}) ->
    #{<<"offer">> := Wire}=maps:get(Ref,Known),
    Wire=/=null andalso not ba_exclusions:blocked(Peer) andalso maps:get(Ref,Lapses,undefined)=/=lapsed.

%% ---- Lapsed promises (ba_gossip) --------------------------------------------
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
unsubscribe(Id,S) ->
    case maps:is_key(Id,maps:get(subscriptions,S)) of
        true -> persist(ba_stream_builder:close_subscription(Id,S));
        false -> S
    end.
stop_contract({Direction,Peer,Key},S) ->
    case Direction of
        receive_audio ->
            Next=lists:foldl(fun({Id,#{intent := I}},Acc) ->
                case maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key of
                    true -> ba_stream_builder:close_paths(Id,Acc);false -> Acc
                end
            end,S,maps:to_list(maps:get(subscriptions,S))),
            Subs = maps:map(fun(Id,#{intent := I}=R) ->
                case maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key of
                    true -> case is_pid(maps:get(media,R)) of true -> ba_stream_builder:withdraw(R);false -> ok end,ba_stream_builder:close_receiver(Id,R);
                    false -> R
                end
            end,maps:get(subscriptions,Next)),Next#{subscriptions := Subs};
        publish ->
            Match=fun({P,Wire}) -> P=:=Peer andalso element(1,ba_stream_routing:unwire(Wire))=:=Key end,
            Next=S#{pending_listeners => maps:filter(fun(K,_) -> not Match(K) end,maps:get(pending_listeners,S,#{}))},
            lists:foldl(fun({PK,R},Acc) ->
                case Match(PK) of true -> ba_stream_builder:close_provider(PK,R,contract_changed,Acc);false -> Acc end
            end,Next,maps:to_list(maps:get(providers,Next)))
    end.
persist(S) ->
    ok = ba_subscription:save(maps:map(fun(_,R) -> maps:get(intent,R) end,maps:get(subscriptions,S))),S.
reject(S) -> ba_diagnostics:count(invalid_control_or_attempt,S#{rejected := maps:get(rejected,S)+1}).
now_ms() -> erlang:monotonic_time(millisecond).
terminate(_,S) -> ba_stream_builder:stop_all(S).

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
    ok=ba_published_state:publish(ba_stream_host_state,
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
      input_paths => input_paths(S),route_decisions => maps:get(route_decisions,S,#{})}.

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

local_id() -> {Pub,_}=ba_authentication:identity(),binary:encode_hex(Pub).
