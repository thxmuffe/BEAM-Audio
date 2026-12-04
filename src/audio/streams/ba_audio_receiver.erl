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
%% attempt is a new ICE connection; the same attempt with a new endpoint is an
%% ICE restart. Liveness belongs to the media path: an attempt ends when its
%% ICE checks fail or its worker stops, and a publication that is not kept
%% lapses (ba_gossip).
-module(ba_audio_receiver).
-behaviour(gen_server).
-export([start_link/0,snapshot/0,subscribe/3,stop/0,stop/1,
         playback/2,set_contract/5,clear_contract/3,register_source/1,
         suspend/0,resume/0,network_changed/0,broadcast_incarnation/0,input_routes/3]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-define(RESEND_MS,1000).
-define(BLOCKED_RETRY_MS,250).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
snapshot() -> call(snapshot).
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
network_changed() -> gen_server:cast(ba_session_scope:ref(?MODULE),network_changed).
%% The media setup supplies authenticated inputs for an original publication.
%% An empty map removes the feed; removing a failed input can resume a standby.
input_routes(Publication,Ssrc,Inputs) -> call({input_routes,Publication,Ssrc,Inputs}).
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
    {ok,queue(#{sources => #{},offers => #{},subscriptions => maps:map(fun(_,I) -> waiting(I) end,Items),
          providers => #{},publications => #{},lapses => #{},contracts => #{},
          suspended => false,resume_after => undefined,rejected => 0})}.
waiting(I) -> #{intent => I,state => waiting_for_source,media => undefined,retry_at => now_ms()}.
handle_call(Request,From,S) ->
    {reply,Reply,Next}=on_call(Request,From,S),
    {reply,Reply,changed(S,Next)}.

handle_info(reconcile,S) ->
    {noreply,reconcile(S#{queued => false})};
handle_info({timeout,Ref,work},#{timer := {Ref,_}}=S) ->
    {noreply,reconcile(S#{timer := undefined})};
handle_info(Message,S) ->
    {noreply,Next}=on_info(Message,S),
    {noreply,changed(S,Next)}.

%% Fold bursts of control changes together, outside the call that changed them.
queue(#{queued := true}=S) -> S;
queue(S) -> self() ! reconcile,S#{queued => true}.

changed(S,Next) ->
    notify(S,Next),
    Keys=[offers,subscriptions,contracts,sources,suspended,lapses],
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

on_call(broadcast_incarnation,_,#{sources := Sources,suspended := Suspended}=S) ->
    Inc=case {Suspended,maps:get(<<"default-output">>,Sources,#{})} of
        {false,#{offer := #{paused := false,incarnation := Active}}} -> Active;
        _ -> undefined
    end,
    {reply,Inc,S};
on_call(snapshot,_,S) ->
    View = maps:map(fun(_,R) ->
        I = maps:get(intent,R),(maps:merge(I,maps:with([state,source_paused,error,mix_ready],R)))#{transport => transport_status(R)}
    end,maps:get(subscriptions,S)),
    Rows = [O#{device => Peer,source_key => Key} || {{Peer,Key},O} <- maps:to_list(maps:get(offers,S))],
    {reply,#{subscriptions => View,offers => Rows,publications => map_size(maps:get(sources,S)),
             providers => map_size(maps:get(providers,S)),
             provider_status => [#{peer => Peer,source => Key,transport => transport_status(R)}
                 || {{Peer,Key},R} <- maps:to_list(maps:get(providers,S))],
             rejected => maps:get(rejected,S),suspended => maps:get(suspended,S),diagnostics => ba_diagnostics:view(S)},S};
on_call({input_routes,Publication,Ssrc,Inputs},_,S) ->
    case configure_feed(Publication,Ssrc,Inputs,S) of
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
        {reply,ok,announce_publication(Key,map_size(Sources)=:=0,S#{sources := Sources#{Key => Entry}})}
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
                {false,_,_} -> disable_output(Id,R),{ok,R#{mix_ready => false}};
                {true,active,false} -> enable_output(Id,R);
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
on_info(audio_engine_ready,S) -> {noreply,queue(maps:remove(feeds,S))};
on_info({ba_audio_engine,Engine,#{event := <<"duplicate_observations">>,observations := Rows}},#{feeds := _}=S) ->
    case Engine=:=ba_session_scope:whereis(ba_audio_engine) of
        true -> {noreply,update_feeds(fun(F,At) -> ba_audio_feed:observe(Rows,At,F) end,S)};
        false -> {noreply,S}
    end;
on_info(probe_feeds,S) ->
    Next=update_feeds(fun ba_audio_feed:probe/2,maps:remove(feed_probe,S)),
    {noreply,schedule_feed_probe(Next)};
on_info(audio_clock_ready,#{lapses := Lapses}=S) ->
    %% Resume can change the relationship between UTC and monotonic time.
    {noreply,queue(lists:foldl(fun publication_lapse/2,S,maps:keys(Lapses)))};
on_info(response_time_ready,S) -> {noreply,queue(maps:remove(activity,S))};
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
                flow -> requested_flow(Peer,Key,V,Next)
            end}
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
        {receiver,Id,R} ->
            kept(R,true),
            {noreply,put_sub(Id,start_playback(Id,R#{state := active}),S)};
        {provider,_,_} -> {noreply,S};
        none -> {noreply,reject(S)}
    end;
on_info({publication_rebound,Pid,Offer},#{sources := Sources}=S) ->
    case [{K,E} || {K,#{pid := P}=E} <- maps:to_list(Sources),P=:=Pid] of
        [{Key,E}] ->
            Next = lists:foldl(fun({{_,Source}=K,R},Acc) ->
                case Source=:=Key of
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
on_info({'DOWN',Ref,process,Pid,Reason},S) ->
    Next = case transport(Pid,S) of
        {receiver,Id,R} ->
            Failure = ba_diagnostics:reason(Reason),
            case Failure of
                normal -> put_sub(Id,closed(Id,R),S);
                %% The stream stopped without the publisher closing it.
                _ -> kept(R,false),put_sub(Id,(closed(Id,R))#{error => Failure},ba_diagnostics:count(Failure,S))
            end;
        {provider,Key,R} ->
            logger:notice("Native provider exited: ~p",[ba_diagnostics:reason(Reason)]),
            refuse(Key,maps:get(attempt,R),<<"closed">>),
            Removed = S#{providers := maps:remove(Key,maps:get(providers,S)),
                         closed => (maps:get(closed,S,#{}))#{Key => maps:get(attempt,R)}},
            case Reason of normal -> Removed;_ -> ba_diagnostics:count(Reason,Removed) end;
        none -> S
    end,
    OldSources = maps:get(sources,Next),
    Sources = maps:filter(fun(_,#{monitor := M}) -> M=/=Ref end,OldSources),
    Updated=Next#{sources := Sources},
    {noreply,lists:foldl(fun announce_publication/2,Updated,maps:keys(OldSources)--maps:keys(Sources))};
on_info(_,S) -> {noreply,S}.

%% No periodic sweep: events run work immediately, and only pending work
%% schedules a wakeup. Durations use monotonic time; a gossip lapse is
%% revalidated against the stored observation and UTC when its deadline fires.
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
    notify(S,Recovered),
    schedule(hold_output(report_activity(Recovered))).

schedule(#{subscriptions := Subs,lapses := Lapses}=S) ->
    Resends=[At || #{resend_at := At,media := P}=R <- maps:values(Subs),is_pid(P),not is_map_key(answer,R)],
    Expiries=[At || At <- maps:values(Lapses),is_integer(At)],
    Now=now_ms(),
    %% A past-due restore that did not start is waiting for a prerequisite
    %% (e.g. a custom clock adapter without a readiness event).
    Retries=[case At=<Now of true -> Now+?BLOCKED_RETRY_MS;false -> At end || {_,At} <- restores(S)],
    case Resends++Expiries++Retries of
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
requested_flow(Peer,Key,#{<<"attempt">> := Attempt,<<"held">> := Held},#{providers := Providers}=S) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} -> gen_server:cast(Media,{flow,Held});
        _ -> ok
    end,
    S.

%% A listener's `listen:`: stopped (null), the same endpoint again (answered
%% again: the listener has not heard the answer), the same attempt with a new
%% endpoint (its ICE restart), an attempt this side already closed (closed
%% again), or a new attempt.
listened(Peer,Key,null,S) ->
    case maps:find({Peer,Key},maps:get(providers,S)) of
        {ok,R} -> close_provider({Peer,Key},R,remote_close,S);
        error -> S
    end;
listened(Peer,Key,#{<<"attempt">> := Attempt}=V,#{providers := Providers}=S) ->
    case {maps:find({Peer,Key},Providers),maps:get({Peer,Key},maps:get(closed,S,#{}),none)} of
        {{ok,#{attempt := Attempt,listen := V}=R},_} ->
            [send(Peer,<<"stream:",Key/binary>>,fun() -> A end) || A <- [maps:get(answer,R,undefined)],A=/=undefined],S;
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

admit(Peer,Key,#{<<"incarnation">> := Inc,<<"attempt">> := Attempt}=V,#{sources := Sources,providers := Providers}=S) ->
    case {maps:find(Key,Sources),maps:is_key({publish,Peer,Key},maps:get(contracts,S))} of
        {{ok,#{offer := #{incarnation := Inc}}=Source},true} when map_size(Providers)<16 ->
            start_provider({Peer,Key},Attempt,V,Source,S);
        {{ok,#{offer := #{incarnation := Inc}}},true} -> refuse({Peer,Key},Attempt,<<"capacity">>),S;
        {{ok,_},_} -> refuse({Peer,Key},Attempt,<<"contract">>),S;
        _ -> refuse({Peer,Key},Attempt,<<"unavailable">>),S
    end.

start_provider({Peer,Key}=ProviderKey,Attempt,V,#{pid := Source,offer := #{profiles := #{channel := D}}},#{providers := Providers}=S) ->
    R = #{source => Key,attempt => Attempt,descriptor => D,listen => V},
    case media((worker(provider,Peer,Key,R))#{source_pid => Source}) of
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
    case send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:answer(Attempt,P) end) of
        undefined -> R;
        A -> R#{answer => A}
    end.
refuse({Peer,Key},Attempt,Reason) ->
    send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:refused(Attempt,Reason) end).

%% ---- Listener side ----------------------------------------------------------------
%% The endpoint for the current attempt, sent now and again until answered.
listen(#{intent := #{device := Peer,source_key := Key},incarnation := Inc,attempt := Attempt}=R,
       #{<<"public">> := Public,<<"ice">> := Sdp}) ->
    case send(Peer,<<"listen:",Key/binary>>,fun() -> ba_stream_format:listen(Inc,Attempt,Public,Sdp) end) of
        undefined -> R;
        V -> (maps:without([answer],R))#{listen => V,resend_at => now_ms()+?RESEND_MS}
    end.
%% Endpoints not answered yet go again.
resend(#{subscriptions := Subs}=S) ->
    Now=now_ms(),
    S#{subscriptions := maps:map(fun
        (_,#{intent := #{device := Peer,source_key := Key},listen := V,resend_at := At,media := M}=R)
                when is_pid(M),At=<Now,not is_map_key(answer,R) ->
            send(Peer,<<"listen:",Key/binary>>,fun() -> V end),R#{resend_at := Now+?RESEND_MS};
        (_,R) -> R
    end,Subs)}.
%% No longer listening to Peer's Key: the publisher closes its side.
withdraw(#{intent := #{device := Peer,source_key := Key}}) ->
    send(Peer,<<"listen:",Key/binary>>,fun() -> null end).

%% The publisher's answer, if it answers the current attempt; a repeat of the
%% answer already taken changes nothing.
answered(Peer,Key,V,#{subscriptions := Subs}=S) ->
    Attempt=maps:get(<<"attempt">>,V),
    case [{Id,R} || {Id,#{intent := #{device := P,source_key := K},attempt := A}=R} <- maps:to_list(Subs),
            P=:=Peer,K=:=Key,A=:=Attempt,is_pid(maps:get(media,R))] of
        [{Id,R}] ->
            case V of
                #{<<"refused">> := Reason} -> put_sub(Id,(close_receiver(Id,R))#{error => Reason},S);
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
              #{suspended := false,offers := Offers,contracts := Contracts}) when State=/=opening ->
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
%% A new attempt: the engine connects, and its endpoint becomes this
%% Device's `listen:` promise (audio_signal).
open(Id,R,S) ->
    case media(worker(receiver,maps:get(device,maps:get(intent,R)),Id,R)) of
        {ok,Pid} ->
            Ref = monitor(process,Pid),
            put_sub(Id,(maps:remove(error,R))#{state := opening,media := Pid,monitor => Ref},S);
        _ -> put_sub(Id,(closed(Id,R))#{error => transport_unavailable},S)
    end.
%% While a stream is meant to play and its publisher is on air, the engine
%% keeps its output open between attempts (a network change, a failed ICE
%% check): on iPhone a closed output ends the audio session, a background app
%% cannot open it again and the OS suspends the app until it is opened.
hold_output(#{suspended := Suspended,offers := Offers,subscriptions := Subs}=S) ->
    Hold=not Suspended andalso lists:any(fun(#{intent := #{device := Peer,source_key := Key}=I}) ->
        maps:get(playing,I,false) andalso maps:is_key({Peer,Key},Offers) end,maps:values(Subs)),
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> maps:remove(held,S);
        Engine ->
            case maps:get(held,S,undefined) of
                {Engine,Hold} -> S;
                _ -> _=ba_audio_engine:send_command(Engine,#{op => hold_output,hold => Hold}),S#{held => {Engine,Hold}}
            end
    end.
clock_ready(S) ->
    Module = ba_settings:app(audio_clock_adapter,ba_clock),
    try ba_subscription:clock_ready(Module:status(),maps:get(resume_after,S)) catch _:_ -> false end.
start_playback(Id,#{intent := #{playing := true},source_paused := false} = R) ->
    case enable_output(Id,R) of {ok,Next} -> Next;{error,E} -> R#{error => E,mix_ready => false} end;
start_playback(_,R) -> R.
enable_output(_,#{media := P}=R) ->
    case native_output(P,{output,play}) of
        ok -> {ok,maps:remove(error,R#{mix_ready => true})};
        E -> E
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
            %% A new source asks Devices allowed to see meters to report them.
            case allowed(Ref,Next) andalso maps:get(<<"refresh_levels">>,Body,false) of
                true -> ba_audio_observer:levels_interest();
                false -> ok
            end,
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
            S#{subscriptions := maps:map(fun(Id,#{intent := #{device := P,source_key := K}}=R) ->
                case P=:=Peer andalso K=:=Key andalso is_pid(maps:get(media,R)) andalso maps:get(source_paused,R,B)=/=B of
                    true -> _ = disable_output(Id,R),start_playback(Id,R#{source_paused => B,mix_ready => false});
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

announce_publication(Key,S) -> announce_publication(Key,false,S).

announce_publication(Key,Refresh,#{sources := Sources}=S) ->
    Wire=case maps:find(Key,Sources) of
        {ok,#{offer := Offer}} -> ba_stream_format:offer(Key,maps:get(incarnation,Offer),Offer);
        error -> null
    end,
    ba_gossip:promise(<<"publication:",Key/binary>>,#{<<"offer">> => Wire,<<"refresh_levels">> => Refresh}),
    %% This Device's own meters too, as a new source starts.
    case Refresh of true -> ba_audio_observer:levels_interest();false -> ok end,
    S.

%% ---- Incoming feed selection ------------------------------------------------------
configure_feed({Origin,Key,Inc}=Publication,Ssrc,Inputs,S)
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
            {Next,Actions}=ba_audio_feed:inputs(Inputs,now_ms(),Feed),
            send_feed_actions(Actions),
            {ok,schedule_feed_probe(S#{feeds => Feeds#{Publication => Next}})}
    end;
configure_feed(_,_,_,_) -> error.

valid_input({Conn,{Peer,Key,Attempt}}) when is_integer(Conn),Conn>0,Conn=<16#ffffffff ->
    ba_hex:valid(Peer,64) andalso valid_source_key(Key) andalso ba_hex:valid(Attempt,32);
valid_input(_) -> false.
valid_source_key(Key) -> is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128.

schedule_feed_probe(#{feeds := Feeds}=S) when map_size(Feeds)>0,not is_map_key(feed_probe,S) ->
    erlang:send_after(1000,self(),probe_feeds),S#{feed_probe => true};
schedule_feed_probe(S) -> S.

update_feeds(Update,#{feeds := Feeds}=S) ->
    Now=now_ms(),
    S#{feeds := maps:map(fun(_,Feed) ->
        {Next,Actions}=Update(Feed,Now),
        send_feed_actions(Actions),Next
    end,Feeds)};
update_feeds(_,S) -> S.

send_feed_actions(Actions) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        send(Peer,<<"flow:",Key/binary>>,fun() -> ba_stream_format:flow(Attempt,Action=:=hold) end)
    end,Actions).

%% A stream setup message to one Device: the value sent, or undefined when it
%% cannot be built (an endpoint without usable candidates): logged, and the
%% attempt times out.
send(Peer,Topic,Value) ->
    try V=Value(),ba_gossip:direct(Peer,Topic,V),V
    catch _:Why -> logger:warning("Stream setup ~ts not sent: ~p",[Topic,Why]),undefined end.

session() ->
    try ba_session:current() of
        {ok,#{session := Session}} -> {ok,Session};
        _ -> {error,unavailable}
    catch exit:_ -> {error,unavailable} end.
membership() -> try ba_session:current() catch exit:_ -> {error,unavailable} end.
transport(Pid,S) ->
    Receivers = [{receiver,Id,R} || {Id,#{media := P}=R} <- maps:to_list(maps:get(subscriptions,S)),P=:=Pid],
    Providers = [{provider,K,R} || {K,#{media := P}=R} <- maps:to_list(maps:get(providers,S)),P=:=Pid],
    case Receivers++Providers of [Match] -> Match;_ -> none end.
put_sub(Id,R,S) -> S#{subscriptions := (maps:get(subscriptions,S))#{Id := R}}.
closed(_,R) ->
    case maps:find(monitor,R) of {ok,Ref} -> demonitor(Ref,[flush]);error -> ok end,
    (maps:without([monitor,attempt,incarnation,descriptor,source_paused,mix_ready,listen,answer,resend_at],R))#{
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
stop_worker(Pid) -> try gen_server:stop(Pid,normal,1000) catch exit:_ -> exit(Pid,kill) end.
unsubscribe(Id,S) ->
    case maps:find(Id,maps:get(subscriptions,S)) of
        {ok,R} -> withdraw(R),_ = close_receiver(Id,R),persist(S#{subscriptions := maps:remove(Id,maps:get(subscriptions,S))});
        error -> S
    end.
stop_matching(Predicate,S) ->
    Subs = maps:map(fun(Id,R) -> case Predicate(R) of true -> close_receiver(Id,R);false -> R end end,maps:get(subscriptions,S)),
    lists:foldl(fun({K,R},Acc) -> case Predicate(R) of true -> close_provider(K,R,link_closed,Acc);false -> Acc end end,
        S#{subscriptions := Subs},maps:to_list(maps:get(providers,S))).
stop_contract({Direction,Peer,Key},S) ->
    case Direction of
        receive_audio ->
            Subs = maps:map(fun(Id,#{intent := I}=R) ->
                case maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key of
                    true -> case is_pid(maps:get(media,R)) of true -> withdraw(R);false -> ok end,close_receiver(Id,R);
                    false -> R
                end
            end,maps:get(subscriptions,S)),S#{subscriptions := Subs};
        publish ->
            case maps:find({Peer,Key},maps:get(providers,S)) of
                {ok,R} -> close_provider({Peer,Key},R,contract_changed,S);
                error -> S
            end
    end.
disconnect_all(S) -> stop_matching(fun(_) -> true end,S).
persist(S) ->
    ok = ba_subscription:save(maps:map(fun(_,R) -> maps:get(intent,R) end,maps:get(subscriptions,S))),S.
reject(S) -> ba_diagnostics:count(invalid_control_or_attempt,S#{rejected := maps:get(rejected,S)+1}).
fresh() -> binary:encode_hex(crypto:strong_rand_bytes(16)).
now_ms() -> erlang:monotonic_time(millisecond).
terminate(_,S) ->
    [stop_worker(P) || #{media := P} <- maps:values(maps:get(subscriptions,S)),is_pid(P)],
    [stop_worker(maps:get(media,R)) || R <- maps:values(maps:get(providers,S))],ok.

format_status(Status) -> maps:map(fun(state,S) -> maps:with([suspended,rejected],S);(log,_) -> [];(_,_) -> redacted end,Status).

resync_clock(Reason) ->
    Module = ba_settings:app(audio_clock_adapter,ba_clock),
    try case erlang:function_exported(Module,resync,1) of
        true -> Module:resync(Reason);false -> Module:resync()
    end catch _:_ -> unavailable end.

transport_status(#{media := P}) when is_pid(P) ->
    try gen_server:call(P,status,100) catch exit:_ -> #{error => unavailable} end;
transport_status(_) -> #{}.

%% Whether this Device may publish Key. Others' publications are trusted: a
%% Device on air acquired on_air first (PLAN 4d).
publication_allowed(Key) ->
    case membership() of
        {ok,#{local_permissions := Held}} -> ba_privileges:may_publish(Held,Key);
        _ -> false
    end.

%% The native engine is the only output: this Device needs its executable.
backend_missing(_) -> not ba_audio_engine:available().
disable_output(_,#{media := P}) when is_pid(P) -> native_output(P,{output,pause});
disable_output(_,_) -> ok.

%% Sent, not awaited: the worker passes it to the engine in its own time.
native_output(P,Command) -> gen_server:cast(P,Command),ok.

missing_backend_reason(_) -> native_backend_unavailable.
