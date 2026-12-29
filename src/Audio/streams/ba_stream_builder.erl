%% The stream builder sets up and tears down streams and connections, on
%% both sides, and decides nothing (ba_stream_routing decides).
%%
%% Stream setup is a direct exchange between the two Devices, never gossip
%% (swarm_gossip:direct/3; ba_stream_format): the listener sends `listen:<source>`
%% to the Device it connects to (its attempt and engine endpoint), that Device
%% answers `stream:<source>` (the attempt it answers, the wrapped stream key and
%% its endpoint, or why it refused or closed). The answering Device feeds the
%% stream from its own source or, as a relay, from its own subscription to it:
%% the listener's steps are the same either way. Nothing repairs a lost
%% message, so the listener sends its endpoint again every ?RESEND_MS until
%% answered, and the other side answers a repeated endpoint with its same
%% answer. A new attempt is a new ICE connection; the same attempt may add ICE
%% candidates or restart ICE with new credentials. Liveness belongs to the media
%% path: an attempt ends when its ICE checks fail or its worker stops.
%%
%% It is the only part of the stream host that starts media workers or talks
%% to the audio engine. Its functions take the host's state and return it.
-module(ba_stream_builder).
-export([listened/4,admit_pending/1,provider_source/3,has_capacity/1,provider_down/4,
         resend/1,withdraw/1,upstream/1,answered/4,opened/3,
         open_primary/3,open_path/4,start_playback/1,
         put_sub/3,closed/2,close_receiver/2,close_subscription/2,
         disconnect_all/1,stop_all/1,kept/2,media_ready/0,network_changed/0,hold_output/1,keep_tail/3,drop_tail/2,silence/3,
         backend_missing/1,missing_backend_reason/1,
         connection_of/2,signal/3,connection_info/3,playback/2,follow_pause/4,close_providers_of/3,contract_ended/2]).
%% The longest Response time (10 s) and a margin.
-define(TAIL_MS,11000).
-define(RESEND_MS,1000).
-define(PROVIDER_LIMIT,16).

%% ---- Serving a listener ----------------------------------------------------------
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
    ba_stream_history:event(listen_received,listener_request,#{peer => Peer,attempt => Attempt}),
    case {maps:find({Peer,Key},Providers),maps:get({Peer,Key},maps:get(closed,S,#{}),none)} of
        {{ok,#{attempt := Attempt,listen := V}=R},_} ->
            [ba_stream_gossip:send(Peer,<<"stream:",Key/binary>>,fun() -> A end) || A <- [maps:get(answer,R,undefined)],A=/=undefined],S;
        {{ok,#{attempt := Attempt,media := Media}=R},_} ->
            gen_server:cast(Media,{signal,ba_stream_format:endpoint(V)}),
            S#{providers := Providers#{{Peer,Key} := (maps:remove(answer,R))#{listen := V}}};
        {error,Attempt} -> refuse({Peer,Key},Attempt,closed),S;
        {{ok,Old},_} ->
            %% Replaced by the listener's new attempt: no "closed" answer, the
            %% new attempt's answer follows.
            admit(Peer,Key,V,stop_provider({Peer,Key},Old,replaced,S));
        {error,_} -> new_listener(Peer,Key,V,S)
    end.

%% A replacement reuses the existing slot. Only new slots and queued
%% listeners waiting for a source need a fresh admission decision.
new_listener(Peer,Key,#{<<"attempt">> := Attempt}=V,S) ->
    case swarm_load:busy() of
        false -> admit(Peer,Key,V,S);
        true ->
            refuse({Peer,Key},Attempt,capacity),
            S#{pending_listeners => maps:remove({Peer,Key},maps:get(pending_listeners,S,#{}))}
    end.

admit(Peer,Key,#{<<"incarnation">> := Inc,<<"attempt">> := Attempt}=V,#{providers := Providers}=S) ->
    {Source0,_}=ba_stream_format:unwire(Key),
    case {provider_source(Source0,Inc,S),maps:is_key({publish,Peer,Source0},maps:get(contracts,S))} of
        {{ok,#{offer := #{incarnation := Inc}}=Source},true} when map_size(Providers)<?PROVIDER_LIMIT ->
            Pending=maps:remove({Peer,Key},maps:get(pending_listeners,S,#{})),
            start_provider({Peer,Key},Attempt,V,Source,S#{pending_listeners => Pending});
        {{ok,#{offer := #{incarnation := Inc}}},true} ->
            ba_stream_history:event(reject_listener,provider_limit,#{peer => Peer,attempt => Attempt,
                providers => map_size(Providers),limit => ?PROVIDER_LIMIT}),
            refuse({Peer,Key},Attempt,capacity),S;
        {{ok,_},_} -> refuse({Peer,Key},Attempt,contract),S;
        {error,true} -> pending_listener(Peer,Key,V,S);
        _ ->
            refuse({Peer,Key},Attempt,unavailable),
            S#{pending_listeners => maps:remove({Peer,Key},maps:get(pending_listeners,S,#{}))}
    end.

pending_listener(Peer,Key,V,S) ->
    Pending=maps:get(pending_listeners,S,#{}),
    Limit=32,
    case maps:is_key({Peer,Key},Pending) of
        false -> ba_stream_history:event(queue_listener,source_unavailable,#{peer => Peer,attempt => maps:get(<<"attempt">>,V),
            pending => map_size(Pending),limit => Limit,accepted => map_size(Pending)<Limit});
        true -> ok
    end,
    case maps:is_key({Peer,Key},Pending) orelse map_size(Pending)<Limit of
        true -> schedule_pending_listeners(S#{pending_listeners => Pending#{{Peer,Key} => V}});
        false -> refuse({Peer,Key},maps:get(<<"attempt">>,V),capacity),S
    end.

%% Listeners waiting for a source this Device did not have yet, asked again.
admit_pending(S) ->
    Pending=maps:get(pending_listeners,S,#{}),
    Next=lists:foldl(fun({{Peer,Key},V},Acc) -> new_listener(Peer,Key,V,Acc) end,S,maps:to_list(Pending)),
    schedule_pending_listeners(Next).

has_capacity(S) -> map_size(maps:get(providers,S,#{}))<?PROVIDER_LIMIT.

schedule_pending_listeners(#{pending_listeners := Pending}=S) when map_size(Pending)>0,not is_map_key(pending_timer,S) ->
    erlang:send_after(1000,self(),retry_pending_listeners),S#{pending_timer => true};
schedule_pending_listeners(S) -> S.

%% Where this Device feeds Key from: its own source, or, as a relay, its own
%% fresh subscription to the same publication.
provider_source(Key,Inc,#{sources := Sources,subscriptions := Subs}=S) ->
    case maps:find(Key,Sources) of
        {ok,#{offer := #{incarnation := Inc},pid := Pid}=Source} when is_pid(Pid) -> {ok,Source};
        _ ->
            case [#{pid => P,offer => #{incarnation => Inc,profiles => #{channel => D}}} ||
                    #{intent := #{source_key := K},incarnation := I,state := active,fresh := true,media := P,descriptor := D} <-
                        maps:values(Subs)++maps:values(maps:get(standbys,S,#{})),
                    K=:=Key,I=:=Inc,is_pid(P)] of
                [Source|_] -> {ok,Source};
                _ -> error
            end
    end.

start_provider({Peer,Wire}=ProviderKey,Attempt,V,#{pid := Source,offer := #{profiles := #{channel := D}}},#{providers := Providers}=S) ->
    {Key,_}=ba_stream_format:unwire(Wire),
    R = #{source => Key,attempt => Attempt,descriptor => D,listen => V},
    case media((worker(provider,Peer,Key,R))#{source_pid => Source,held => maps:get(<<"held">>,V,false)}) of
        {ok,Pid} ->
            Attached = try gen_server:call(Source,{attach,Pid},100) catch exit:_ -> unavailable end,
            case Attached of
                ok ->
                    ba_stream_history:event(admit,source_attached,#{peer => Peer,attempt => Attempt,
                        providers => map_size(Providers),limit => ?PROVIDER_LIMIT}),
                    Ref = monitor(process,Pid),
                    gen_server:cast(Pid,{signal,ba_stream_format:endpoint(V)}),
                    S#{providers := Providers#{ProviderKey => R#{media => Pid,monitor => Ref}}};
                _ ->
                    logger:warning("Native provider attach failed: ~p",[Attached]),
                    stop_worker(Pid),
                    refuse(ProviderKey,Attempt,unavailable),S
            end;
        _ -> refuse(ProviderKey,Attempt,transport),S
    end.

%% The answer is kept, to repeat it to a repeated endpoint.
answer({Peer,Key},#{attempt := Attempt}=R,P) ->
    case ba_stream_gossip:send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:answer(Attempt,P) end) of
        undefined -> R;
        A -> R#{answer => A}
    end.
refuse({Peer,Key},Attempt,Reason) ->
    ba_stream_history:event(refuse,Reason,#{peer => Peer,attempt => Attempt}),
    ba_stream_gossip:send(Peer,<<"stream:",Key/binary>>,fun() -> ba_stream_format:refused(Attempt,Reason) end).

%% A provider's worker stopped: the listener hears "closed".
provider_down(Key,R,Reason,S) ->
    logger:notice("Native provider exited: ~p",[swarm_diagnostics:reason(Reason)]),
    refuse(Key,maps:get(attempt,R),closed),
    Removed = S#{providers := maps:remove(Key,maps:get(providers,S)),
                 closed => (maps:get(closed,S,#{}))#{Key => maps:get(attempt,R)}},
    case Reason of normal -> Removed;_ -> swarm_diagnostics:count(Reason,Removed) end.

%% ---- Listening --------------------------------------------------------------------
%% The endpoint for the current attempt, sent now and again until answered.
listen(#{intent := #{source_key := Key},incarnation := Inc,attempt := Attempt}=R,
       #{<<"public">> := Public,<<"ice">> := Sdp}) ->
    Peer=upstream(R),
    Held=maps:get(initially_held,R,false),
    ba_stream_history:path(listen,endpoint_ready,R,#{held => Held}),
    case ba_stream_gossip:send(Peer,<<"listen:",(ba_stream_format:wire(Key,Inc))/binary>>,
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
            ba_stream_history:path(resend,unanswered,R,#{waited_ms => Now-At+?RESEND_MS,threshold_ms => ?RESEND_MS}),
            ba_stream_gossip:send(upstream(R),<<"listen:",(ba_stream_format:wire(Key,maps:get(incarnation,R,<<>>)))/binary>>,fun() -> V end),R#{resend_at := Now+?RESEND_MS};
        (_,R) -> R
    end,
    S#{subscriptions := maps:map(Resend,Subs),standbys => maps:map(Resend,maps:get(standbys,S,#{}))}.
%% No longer listening to Peer's Key: the publisher closes its side.
withdraw(#{intent := #{source_key := Key}}=R) ->
    ba_stream_gossip:send(upstream(R),<<"listen:",(ba_stream_format:wire(Key,maps:get(incarnation,R,<<>>)))/binary>>,fun() -> null end).

upstream(#{upstream := Peer}) -> Peer;
upstream(#{intent := #{device := Peer}}) -> Peer.

%% The answer to this Device's `listen:`, if it answers the current attempt;
%% a repeat of the answer already taken changes nothing. A refusal closes the
%% connection and goes back to the caller, routing decides what next:
%% {refused,Subscription,Peer,Reason,playing | standby,State}.
answered(Peer,Key,V,#{subscriptions := Subs}=S) ->
    Attempt=maps:get(<<"attempt">>,V),
    Paths=[{{path,Id,P},R} || {{Id,P},R} <- maps:to_list(maps:get(standbys,S,#{}))],
    case [{Id,R} || {Id,#{intent := #{source_key := K},attempt := A}=R} <- maps:to_list(Subs)++Paths,
            upstream(R)=:=Peer,ba_stream_format:wire(K,maps:get(incarnation,R,<<>>))=:=Key,A=:=Attempt,is_pid(maps:get(media,R))] of
        [{Id,R}] ->
            Result=case V of #{<<"refused">> := Wire} -> ba_stream_format:refusal(Wire);_ -> accepted end,
            ba_stream_history:path(answer_received,Result,R,
                #{ssrc => maps:get(<<"ssrc">>,V,undefined)}),
            case Result of
                Reason when Reason=/=accepted,is_tuple(Id) ->
                    {path,Parent,RoutePeer}=Id,
                    _=close_receiver(Id,R),
                    {refused,Parent,RoutePeer,Reason,standby,
                        S#{standbys => maps:remove({Parent,RoutePeer},maps:get(standbys,S,#{}))}};
                Reason when Reason=/=accepted ->
                    {refused,Id,Peer,Reason,playing,put_sub(Id,(close_receiver(Id,R))#{error => Reason},S)};
                _ when map_get(answer,R)=:=V -> {ok,S};
                _ -> gen_server:cast(maps:get(media,R),{signal,ba_stream_format:stream(V)}),{ok,put_sub(Id,R#{answer => V},S)}
            end;
        %% An answer to an attempt that already ended.
        [] -> {ok,swarm_diagnostics:count(stale_media_signal,S)}
    end.

%% The playing connection opened: it plays if it is meant to.
opened(Id,R,S) ->
    ba_stream_history:path(primary_open,transport_ready,R,#{}),
    kept(R,true),
    put_sub(Id,start_playback(R#{state := active,fresh => false}),S).

%% A subscriber says whether the publication it opened was kept: the stream
%% opened, or it timed out or stopped without the publisher closing it
%% (swarm_gossip; a publication that lapsed loses its offer in the host).
kept(#{intent := #{device := Peer,source_key := Key}},Kept) ->
    swarm_gossip:kept(Peer,<<"publication:",Key/binary>>,Kept).

%% ---- Media workers and output ----------------------------------------------------
%% A media worker on the engine; without a Session runtime there is none.
media(Args) -> try ba_stream_payload:start_media(Args) catch _:_ -> {error,unavailable} end.
worker(Role,Peer,Id,R) -> #{role => Role,owner => self(),peer => Peer,subscription => Id,
    attempt => maps:get(attempt,R),descriptor => maps:get(descriptor,R)}.

%% A playing connection (open_primary) or a held standby (open_path) to the
%% neighbour routing chose.
open_primary(Id,R,S) ->
    case media(worker(receiver,upstream(R),Id,R)) of
        {ok,Pid} ->
            Ref = monitor(process,Pid),
            put_sub(Id,(maps:remove(error,R))#{state := opening,media := Pid,monitor => Ref,initially_held => false},S);
        _ -> ba_stream_history:path(open_failed,transport_unavailable,R,#{}),
             put_sub(Id,(closed(Id,R))#{error => transport_unavailable},S)
    end.

open_path(Id,Peer,R,S) ->
    Path=(maps:without([monitor,listen,answer,resend_at,error,mix_ready],R))#{
        upstream => Peer,attempt => swarm_hex:random(16),initially_held => true},
    ba_stream_history:path(open_standby,held_backup,Path,#{}),
    case media(worker(receiver,Peer,Id,Path)) of
        {ok,Pid} ->
            Ref=monitor(process,Pid),
            {ok,put_sub({path,Id,Peer},Path#{state := opening,media := Pid,monitor => Ref},S)};
        _ -> ba_stream_history:path(open_failed,transport_unavailable,Path,#{}),error
    end.

media_ready() -> ba_stream_payload:ready().
%% Media workers check their addresses now instead of at their next poll;
%% they reconnect only if the addresses really changed.
network_changed() -> [P ! network_hint || P <- ba_stream_payload:media()],ok.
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
    case ba_stream_payload:engine() of
        undefined -> maps:remove(held,S);
        Engine ->
            case maps:get(held,S,undefined) of
                {Engine,Hold,Keep} -> S;
                _ -> _=ba_stream_payload:hold_output(Engine,Hold,Keep),S#{held => {Engine,Hold,Keep}}
            end
    end.
start_playback(#{intent := #{playing := true},source_paused := false} = R) ->
    enable_output(R);
start_playback(R) -> R.
enable_output(#{media := P}=R) ->
    ba_stream_history:path(play,output_requested,R,#{}),
    native_output(P,{output,play}),
    maps:remove(error,R#{mix_ready => true}).

%% ---- Which connection a worker carries ------------------------------------------
%% {receiver,Subscription,R} (a standby: {path,Subscription,Peer}),
%% {provider,{Peer,Wire},R} or none.
connection_of(Pid,S) ->
    Receivers = [{receiver,Id,R} || {Id,#{media := P}=R} <- maps:to_list(maps:get(subscriptions,S)),P=:=Pid],
    Paths = [{receiver,{path,Id,Peer},R} || {{Id,Peer},#{media := P}=R} <- maps:to_list(maps:get(standbys,S,#{})),P=:=Pid],
    Providers = [{provider,K,R} || {K,#{media := P}=R} <- maps:to_list(maps:get(providers,S)),P=:=Pid],
    case Receivers++Paths++Providers of [Match] -> Match;_ -> none end.

%% The engine's endpoint for an attempt: a listener sends it, the serving
%% side answers with it.
signal(Pid,P,S) ->
    case connection_of(Pid,S) of
        {receiver,Id,R} -> {ok,put_sub(Id,listen(R,P),S)};
        {provider,Key,R} -> {ok,S#{providers := (maps:get(providers,S))#{Key := answer(Key,R,P)}}};
        none -> unknown
    end.

%% Workers push bounded topology changes; graph readers use the published copy.
connection_info(Pid,Info,S) ->
    case connection_of(Pid,S) of
        none -> S;
        {_,_,R} ->
            Named=case maps:find(source,R) of
                {ok,Key} -> Info#{source_key => Key};
                error -> Info
            end,
            S#{connections => (maps:get(connections,S,#{}))#{Pid => Named}}
    end.

%% The listener starts or stops playing a subscription's stream.
playback(R,false) -> ba_stream_history:path(pause,output_requested,R,#{}),disable_output(R),{ok,R#{mix_ready => false}};
playback(R,true) ->
    case {maps:get(state,R),maps:get(source_paused,R,false)} of
        {active,false} -> {ok,enable_output(R)};
        {active,true} -> {ok,R#{mix_ready => false}};
        _ -> {error,subscription_not_active}
    end.

%% A publisher paused or resumed Key: the open streams of it follow.
follow_pause(Peer,Key,Paused,#{subscriptions := Subs}=S) ->
    S#{subscriptions := maps:map(fun(_,#{intent := #{device := P,source_key := K}}=R) ->
        case P=:=Peer andalso K=:=Key andalso is_pid(maps:get(media,R)) andalso maps:get(source_paused,R,Paused)=/=Paused of
            true -> ba_stream_history:path(follow_source,pause_changed,R,#{paused => Paused}),
                    _ = disable_output(R),start_playback(R#{source_paused => Paused,mix_ready => false});
            false -> R
        end
    end,Subs)}.

%% ---- Closing ------------------------------------------------------------------------
put_sub({path,Id,Peer},R,S) -> S#{standbys => (maps:get(standbys,S,#{}))#{{Id,Peer} => R}};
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
    refuse(Key,maps:get(attempt,R),closed),
    Next=stop_provider(Key,R,Reason,S),
    Next#{closed => (maps:get(closed,Next,#{}))#{Key => maps:get(attempt,R)}}.
stop_provider(Key,R,Reason,S) ->
    logger:notice("Native provider closed: ~p",[Reason]),
    demonitor(maps:get(monitor,R),[flush]),stop_worker(maps:get(media,R)),
    S#{providers := maps:remove(Key,maps:get(providers,S))}.
stop_worker(Pid) -> gen_server:cast(Pid,close).
%% The listener's own stop: these receivers go silent now instead of playing out.
drop(Rows) -> _=[gen_server:cast(P,drop) || #{media := P} <- Rows,is_pid(P)],ok.

%% Peer took Key off air: this Device's listening to it stops now.
silence(Peer,Key,#{subscriptions := Subs}=S) ->
    case maps:filter(fun(_,#{intent := I}) -> maps:get(device,I)=:=Peer andalso maps:get(source_key,I)=:=Key end,Subs) of
        Heard when map_size(Heard)>0 ->
            drop(maps:values(Heard)++[R || {{Id,_},R} <- maps:to_list(maps:get(standbys,S,#{})),is_map_key(Id,Heard)]),
            drop_tails(S);
        _ -> S
    end.

%% Speakers whose attempt ended without the listener asking: the engine plays
%% what it received, for at most the longest Response time, unless the next
%% attempt has joined the buffer by then.
keep_tail(Ssrc,Owner,S) ->
    _=erlang:send_after(?TAIL_MS,self(),{drop_tail,{Ssrc,Owner}}),
    S#{tails => (maps:get(tails,S,#{}))#{{Ssrc,Owner} => []}}.
drop_tail({Ssrc,Owner}=Tail,S) ->
    Tails=maps:get(tails,S,#{}),
    case {maps:is_key(Tail,Tails),ba_stream_payload:engine()} of
        {true,Engine} when is_pid(Engine) -> _=ba_stream_payload:stop_speaker(Engine,Ssrc,Owner),ok;
        _ -> ok
    end,
    S#{tails => maps:remove(Tail,Tails)}.
drop_tails(S) -> lists:foldl(fun drop_tail/2,S,maps:keys(maps:get(tails,S,#{}))).
close_paths(Id,S) ->
    Paths=maps:get(standbys,S,#{}),
    [begin withdraw(R),close_receiver({path,Id,Peer},R) end || {{Sub,Peer},R} <- maps:to_list(Paths),Sub=:=Id],
    S#{standbys => maps:filter(fun({Sub,_},_) -> Sub=/=Id end,Paths)}.
%% A subscription ends: its connections close and the Devices feeding it hear.
close_subscription(Id,S) ->
    case maps:find(Id,maps:get(subscriptions,S)) of
        {ok,R} ->
            drop([R|[P || {{Sub,_},P} <- maps:to_list(maps:get(standbys,S,#{})),Sub=:=Id]]),
            Next=close_paths(Id,drop_tails(S)),withdraw(R),_ = close_receiver(Id,R),
            Next#{subscriptions := maps:remove(Id,maps:get(subscriptions,Next))};
        error -> S
    end.
disconnect_all(#{subscriptions := Items}=S) ->
    drop(maps:values(Items)++maps:values(maps:get(standbys,S,#{}))),
    Next=lists:foldl(fun close_paths/2,drop_tails(S),maps:keys(Items)),
    Subs=maps:map(fun close_receiver/2,Items),
    lists:foldl(fun({K,R},Acc) -> close_provider(K,R,link_closed,Acc) end,
        Next#{subscriptions := Subs},maps:to_list(maps:get(providers,Next))).
%% Key's source was rebound: the listeners it served hear "closed".
close_providers_of(Key,Reason,S) ->
    lists:foldl(fun({{_,Source}=K,R},Acc) ->
        case element(1,ba_stream_format:unwire(Source))=:=Key of
            true -> close_provider(K,R,Reason,Acc);
            false -> Acc
        end
    end,S,maps:to_list(maps:get(providers,S))).
%% A contract ended or changed: this Device stops receiving Key from Peer, or
%% stops serving Peer Key (pending listeners included).
contract_ended({Direction,Peer,Key},S) ->
    case Direction of
        subscribe ->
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
            Match=fun({P,Wire}) -> P=:=Peer andalso element(1,ba_stream_format:unwire(Wire))=:=Key end,
            Next=S#{pending_listeners => maps:filter(fun(K,_) -> not Match(K) end,maps:get(pending_listeners,S,#{}))},
            lists:foldl(fun({PK,R},Acc) ->
                case Match(PK) of true -> close_provider(PK,R,contract_changed,Acc);false -> Acc end
            end,Next,maps:to_list(maps:get(providers,Next)))
    end.
%% The host is stopping: every worker closes.
stop_all(S) ->
    drop(maps:values(maps:get(subscriptions,S))++maps:values(maps:get(standbys,S,#{}))),
    _=drop_tails(S),
    [stop_worker(P) || #{media := P} <- maps:values(maps:get(subscriptions,S)),is_pid(P)],
    [stop_worker(P) || #{media := P} <- maps:values(maps:get(standbys,S,#{})),is_pid(P)],
    [stop_worker(maps:get(media,R)) || R <- maps:values(maps:get(providers,S))],ok.

%% ---- The payload -----------------------------------------------------------------
%% The payload is the only output: without it this Device cannot listen.
backend_missing(_) -> not ba_stream_payload:available().
disable_output(#{media := P}) when is_pid(P) -> native_output(P,{output,pause});
disable_output(_) -> ok.

%% Sent, not awaited: the worker passes it to the engine in its own time.
native_output(P,Command) -> gen_server:cast(P,Command),ok.

missing_backend_reason(_) -> native_backend_unavailable.
now_ms() -> erlang:monotonic_time(millisecond).
