%% Fixed local audio Worker. Existing scoped Streams are the audio job protocol.
%% Consent/Contracts are local; publication and receiving never enable each other.
-module(ba_audio_worker).
-behaviour(gen_server).
-export([start_link/1,changed/1,input_changed/1,control/4,refresh_engine/1,restart_host/0]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([start_job/1,capture_allowed/3]).
-endif.
start_link(Owner) -> gen_server:start_link(?MODULE,Owner,[]).
changed(Pid) -> gen_server:cast(Pid,changed).
input_changed(Pid) -> gen_server:cast(Pid,input_changed).
refresh_engine(Pid) -> gen_server:call(Pid,refresh_engine,10000).
control(Pid,Control,Desired,Id) -> gen_server:cast(Pid,{control,Control,Desired,Id}).
%% Native host notification, outside the audio supervisor: stop captures before
%% replacing their controller. Existing receiver intents retry through OTP.
%% This prototype restarts streams; it does not migrate native buffers/ICE.
%% `changed` tells the caller (ba_session_device_handler:refresh/0) to re-reconcile.
restart_host() ->
    Engine=swarm_session_scope:whereis(ba_audio_engine),
    Current=case Engine of
        undefined -> undefined;
        _ -> try gen_server:call(Engine,target) catch exit:_ -> undefined end
    end,
    case Current=:=ba_audio_engine_transport:target() of
        true -> ok;
        false ->
            [ba_audio_capture:stop(K) || K <- [microphone,broadcast]],
            case swarm_session_scope:whereis(ba_audio_engine) of
                undefined -> ok;
                _ -> ok=supervisor:terminate_child(swarm_session_scope:ref(ba_audio_sup),ba_audio_engine)
            end,
            swarm_trace:emit(<<"engine_host_changed">>,#{stage => <<"control">>}),
            changed
    end.

init(Owner) ->
    process_flag(trap_exit,true),monitor(process,Owner),
    {ok,#{owner => Owner,contracts => [],errors => #{},retry => undefined,actions => #{},confirmations => #{},waiting => #{}},{continue,reconcile}}.
handle_continue(reconcile,S) -> {noreply,reconcile(S)}.
handle_call(refresh_engine,_,S) ->
    Result=restart_host(),
    {reply,Result,queue(S#{errors := #{}})};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(changed,S) -> {noreply,queue(S#{errors := #{}})};
handle_cast(input_changed,S) -> {noreply,queue(S)};
handle_cast({control,Control,Desired,Id},S) ->
    {noreply,submit_control(Control,Desired,Id,S)};
handle_cast(_,S) -> {noreply,S}.
handle_info(reconcile,S) -> {noreply,reconcile(maps:remove(queued,S))};
handle_info({timeout,Ref,retry},#{retry := Ref}=S) -> {noreply,queue(S#{retry := undefined})};
handle_info({'DOWN',_,process,Owner,_},#{owner := Owner}=S) -> {stop,normal,S};
handle_info({'DOWN',Ref,process,_,Outcome},#{actions := Actions}=S) ->
    case [Control || {Control,#{monitor := Monitor}} <- maps:to_list(Actions),Monitor=:=Ref] of
        [Control] -> {noreply,control_done(Control,Outcome,S)};
        [] -> {noreply,confirmation_done(Ref,Outcome,S)}
    end;
handle_info(_,S) -> {noreply,S}.

submit_control(Control,Desired,Id,#{actions := Actions,waiting := Waiting}=S) ->
    case {ba_audio_controls:current(Control,Id),maps:is_key(Control,Actions)} of
        {false,_} -> S;
        {true,true} -> S#{waiting := Waiting#{Control => {Desired,Id}}};
        {true,false} ->
            {Pid,Ref}=start_job(fun() -> {applied,apply_control(Control,Desired)} end),
            S#{actions := Actions#{Control => #{pid => Pid,monitor => Ref,desired => Desired,id => Id}}}
    end.
apply_control(Control,Desired) ->
    try ba_audio_controls:apply_request(Control,Desired)
    catch error:{badmatch,{error,Reason}} -> {error,Reason};
          exit:{timeout,_} -> {error,audio_control_timed_out};
          _:_ -> {error,audio_control_failed}
    end.
control_done(Control,Outcome,#{owner := Owner,actions := Actions,waiting := Waiting}=S) ->
    {#{id := Id,desired := Desired},Running}=maps:take(Control,Actions),
    Result=case Outcome of {applied,Value} -> Value;_ -> {error,audio_control_failed} end,
    Owner ! {audio_control_applied,self(),Control,Id,Result},
    Next=case {Control,Desired,Result} of
        {speaker,false,ok} -> S#{confirm_mute => Id};
        {speaker,_,_} -> maps:remove(confirm_mute,S);
        _ -> S
    end,
    Ready=queue(Next#{actions := Running,errors := #{}}),
    case maps:take(Control,Waiting) of
        {{Then,LaterId},Rest} -> submit_control(Control,Then,LaterId,Ready#{waiting := Rest});
        error -> Ready
    end.
%% Several input notifications can represent one transition. Read the current
%% values once after already queued notifications have been handled.
queue(#{queued := true}=S) -> S;
queue(S) -> self() ! reconcile,S#{queued => true}.

retry(true,#{retry := undefined}=S) -> S#{retry := erlang:start_timer(1000,self(),retry)};
retry(false,#{retry := Ref}=S) when is_reference(Ref) -> erlang:cancel_timer(Ref),S#{retry := undefined};
retry(_,S) -> S.

reconcile(S) ->
    %% The mic and speaker buttons are live actions on top of the gates: the
    %% microphone sends only while its button is on, the speaker plays unless muted.
    Gates=ba_audio_controls:consent(),
    %% The mic button is on but Recording is not allowed: with Ask, raise a
    %% request this Device's user answers in Requests (deduplicated there).
    case swarm_settings:get(mic_live,false)=:=true andalso not maps:get(microphone,Gates,false) of
        true -> swarm_device_config:request_async(microphone,<<"local">>);
        false -> ok
    end,
    %% Likewise the speaker: unmuted while Playback is not allowed.
    case swarm_settings:get(muted,false)=/=true andalso not maps:get(speaker,Gates,false) of
        true -> swarm_device_config:request_async(speaker,<<"local">>);
        false -> ok
    end,
    Requested=Gates#{microphone := maps:get(microphone,Gates) andalso swarm_settings:get(mic_live,false) =:= true,
                     speaker := maps:get(speaker,Gates) andalso swarm_settings:get(muted,false) =/= true},
    {Held,Current}=swarm_session:membership_view(),
    OnAir=lists:member(<<"on_air">>,Held),
    Desired=Requested#{broadcast := maps:get(broadcast,Requested) andalso OnAir},
    Consent=case swarm_settings:app(audio_suspended,false) of
        true -> maps:map(fun(_,_) -> false end,Desired);false -> Desired
    end,
    %% A Bridge with its speaker off still receives, silently, to pass it on.
    Play=maps:get(speaker,Consent),
    Listen=Play orelse (ba_stream_bridge:enabled() andalso maps:get(speaker,Gates) andalso not swarm_settings:app(audio_suspended,false)),
    [ba_audio_capture:stop(K) || K <- [microphone,broadcast],not maps:get(K,Consent),maps:get(state,ba_audio_capture:status(K))=/=stopped],
    case Current of
        {ok,Session,Contacts} ->
            ok=ba_audio_sup:ensure_started(),
            Reach=ba_stream_bridge:reach(),
            maps:get(reach,S,0)=:=Reach orelse swarm_gossip:promise(<<"reach">>,Reach),
            %% With the speaker on, the engine runs even before anything plays.
            [_=ba_audio_engine:ensure() || maps:get(speaker,Consent),ba_audio_engine:available()],
            ba_stream_host:keep_output(maps:get(speaker,Consent)),
            ba_audio_capture:speaker(broadcast,maps:get(speaker,Consent)),
            Connected=S#{reach => Reach},
            Captured=lists:foldl(fun(K,Acc) -> capture(K,maps:get(K,Consent),Acc) end,Connected,[microphone,broadcast]),
            View=ba_stream_host:published_snapshot(),
            Self=swarm_authentication:device_id(),
            Local=[ba_audio:describe(P) || P <- ba_audio:sources()],
            Publish=[{publish,P,maps:get(source_key,O),ba_subscription:contract(Session,Self,#{receiver => P,source => maps:get(source_key,O)})}
                || P <- Contacts,not swarm_exclusions:blocked(P),O <- Local],
            %% Heard once: a Broadcast this Device receives better in another of
            %% its Sessions is left alone here, and as a Bridge offered on.
            {Skip,Carry}=ba_stream_bridge:plan(swarm_session_scope:current()),
            Offers=[O || #{device := D,source_key := K}=O <- maps:get(offers,View,[]),not swarm_exclusions:blocked(D),
                not swarm_exclusions:blocked(ba_stream_bridge:origin(D,K)),not lists:member({D,K},Skip)],
            ok=ba_stream_host:carry(case Listen of true -> Carry;false -> #{} end),
            Carried=[{publish,P,K,ba_subscription:contract(Session,Self,#{receiver => P,source => K})}
                || P <- Contacts,not swarm_exclusions:blocked(P),Listen,K <- maps:keys(Carry)],
            %% "Open your speakers": an ON AIR Device's offer asks this Device's
            %% Playback consent; with Ask, its user sees which Device asks.
            case maps:get(speaker,Gates) of
                false -> [swarm_device_config:request_async(speaker,maps:get(device,O)) || O <- Offers];
                true -> ok
            end,
            Receive=case Listen of
                true -> [{subscribe,maps:get(device,O),maps:get(source_key,O),
                    ba_subscription:contract(Session,maps:get(device,O),#{receiver => Self,source => maps:get(source_key,O)})} || O <- Offers];
                false -> []
            end,
            %% A receiving Device can also provide that stream to its contacts.
            %% The provider still waits until it has fresh authenticated audio.
            Forward=case Listen of
                true -> [{publish,P,maps:get(source_key,O),
                    ba_subscription:contract(Session,Self,#{receiver => P,source => maps:get(source_key,O)})}
                    || P <- Contacts,not swarm_exclusions:blocked(P),O <- Offers,P=/=maps:get(device,O)];
                false -> []
            end,
            Existing=Publish++Receive++Carried,
            Wanted=lists:sublist(Existing++[C || C <- lists:usort(Forward),not lists:member(C,Existing)],32),
            [ba_stream_host:clear_contract(D,P,K) || {D,P,K,_}=C <- maps:get(contracts,S),not lists:member(C,Wanted)],
            [ba_stream_host:set_contract(D,P,K,C,1) || {D,P,K,C} <- Wanted],
            Subs=maps:get(subscriptions,View,#{}),
            [ba_stream_host:stop(Id) || {Id,#{device := D,source_key := K}} <- maps:to_list(Subs),
                not Listen orelse swarm_exclusions:blocked(D) orelse lists:member({D,K},Skip)],
            %% The key of a bridged Broadcast changes with its route.
            [ba_stream_host:forget(Id) || {Id,#{device := D,source_key := K}} <- maps:to_list(Subs),ba_stream_bridge:bridged(K)=/=false,
                not lists:any(fun(#{device := P,source_key := Q}) -> P=:=D andalso Q=:=K end,maps:get(offers,View,[]))],
            Playback=case Listen of
                false -> [];
                true ->
                    [begin P=maps:get(device,O),K=maps:get(source_key,O),
                        case lists:any(fun(I) -> maps:get(device,I)=:=P andalso maps:get(source_key,I)=:=K end,maps:values(Subs)) of
                            false -> ba_stream_host:subscribe(P,K,channel);true -> ok
                        end
                    end || O <- Offers],
                    [ba_stream_host:playback(Id,case Play of true -> start;false -> stop end) ||
                        {Id,#{state := active,playing := Playing}} <- maps:to_list(Subs),Playing=/=Play]
            end,
            NextView=ba_stream_host:published_snapshot(),
            Speaker=case maps:get(speaker,Consent) of
                false -> #{state => disabled};
                true ->
                    Failures=[R || {error,R} <- Playback]++[maps:get(error,I) || I <- maps:values(maps:get(subscriptions,NextView,#{})),
                        maps:get(playing,I,false),maps:is_key(error,I)],
                    LocalPlaying=maps:get(speaker,maps:get(broadcast,maps:get(audio,Captured,#{}),#{}),false),
                    Playing=LocalPlaying orelse lists:any(fun(I) -> maps:get(playing,I,false) andalso maps:get(state,I)=:=active andalso maps:get(mix_ready,I,false) end,
                        maps:values(maps:get(subscriptions,NextView,#{}))),
                    case Failures of
                        [Reason|_] -> #{state => error,error => printable(Reason)};
                        [] -> #{state => case Playing of true -> running;false -> ready end}
                    end
            end,
            Audio0=(maps:get(audio,Captured,#{}))#{speaker => Speaker},
            Audio=case maps:get(broadcast,Requested) andalso not OnAir of
                true -> Audio0#{broadcast => #{state => waiting_for_privilege,error => <<"This Device needs the on-air privilege.">>}};
                false -> Audio0
            end,
            %% A Device is on air while it sends sound to the Session: this Device
            %% when it publishes a source, a peer when it offers one.
            OnAirNow=lists:usort([Self || Local=/=[]]++
                ba_stream_bridge:heard(maps:get(offers,View,[])++[O#{device => Self,source_key => K} || K := #{offer := O} <- Carry,Listen])),
            Reported=report_audio(Audio,Captured),
            Pending=(Listen andalso lists:any(fun(#{fresh := Fresh}) -> not Fresh end,maps:values(Carry))) orelse lists:any(fun(#{state := State}) -> State=:=waiting_for_clock end,maps:values(Audio))
                orelse lists:any(fun({error,_}) -> true;(_) -> false end,Playback),
            announce_on_air(OnAirNow,retry(Pending,Reported#{contracts := Wanted}));
        _ ->
            ba_stream_host:keep_output(false),
            Audio=maps:map(fun(_,B) -> #{state => case B of true -> waiting_for_membership;false -> disabled end} end,Consent),
            retry(false,(report_audio(Audio,S))#{on_air => []})
    end.

report_audio(Audio,#{owner := Owner}=S) ->
    Owner ! {audio_state,self(),Audio},
    case maps:take(confirm_mute,S) of
        {Id,Next} ->
            case ba_audio_controls:current(speaker,Id) of
                true ->
                    Worker=self(),
                    {Pid,Ref}=start_job(fun() -> {confirmed,ba_audio_controls:confirm_mute()} end),
                    Confirmations=maps:get(confirmations,Next,#{}),
                    Next#{confirmations => Confirmations#{Ref => #{pid => Pid,id => Id,worker => Worker}}};
                false -> Next
            end;
        error -> S
    end.
%% Each change becomes a local chat line; the chat process owns the wording.
announce_on_air(Now,S) ->
    Before=maps:get(on_air,S,[]),
    case swarm_session_scope:whereis(swarm_chat) of
        undefined -> ok;
        Chat -> [Chat ! {on_air,D,true} || D <- Now,not known(D,Before)],[Chat ! {on_air,D,false} || D <- Before,not known(D,Now)]
    end,
    S#{on_air => Now}.
%% A broadcaster's name may arrive after its broadcast.
known({D,Origin,_},Rows) -> lists:any(fun({P,O,_}) -> {P,O}=:={D,Origin};(_) -> false end,Rows);
known(D,Rows) -> lists:member(D,Rows).
capture(K,false,S) -> S#{audio => (maps:get(audio,S,#{}))#{K => #{state => disabled}}};
capture(K,true,S) ->
    case capture_allowed(K,true,S) of
        false -> capture(K,false,S);
        true -> capture_enabled(K,S)
    end.
%% A stop command has already taken responsibility for capture teardown.
%% Reconciliation must not restart it while the command revokes its gate.
capture_allowed(K,Allowed,S) ->
    case maps:find(K,maps:get(actions,S,#{})) of
        {ok,#{desired := false}} -> false;
        _ -> Allowed
    end.
capture_enabled(K,S) ->
    Status=ba_audio_capture:status(K),State=maps:get(state,Status),
    Result=case {State,maps:find(K,maps:get(errors,S))} of
        {error,_} -> Status;
        {unsupported,_} -> Status;
        {_,{ok,E}} -> #{state => error,error => E};
        {stopped,_} ->
            case ba_audio_capture:start(K) of ok -> #{state => starting};{error,waiting_for_clock} -> #{state => waiting_for_clock};{error,R} -> #{state => error,error => printable(R)} end;
        _ -> Status
    end,
    Errors=case Result of #{state := error,error := Reason} -> (maps:get(errors,S))#{K => Reason};_ -> maps:get(errors,S) end,
    S#{audio => (maps:get(audio,S,#{}))#{K => Result},errors := Errors}.
printable(R) when is_binary(R) -> R;
printable(R) -> iolist_to_binary(io_lib:format("~p",[R])).
%% Both kinds of temporary work belong to this worker. Abnormal owner death
%% propagates through links; normal shutdown explicitly cancels and joins them.
start_job(Work) ->
    swarm_session_scope:spawn_link_monitor(fun() -> exit(Work()) end).

confirmation_done(Ref,Outcome,S) ->
    case maps:take(Ref,maps:get(confirmations,S,#{})) of
        {#{id := Id,worker := Worker},Rest} ->
            Result=case Outcome of {confirmed,Value} -> Value;_ -> {failed,audio_control_failed} end,
            maps:get(owner,S) ! {audio_control_finished,Worker,speaker,Id,Result},
            S#{confirmations => Rest};
        error -> S
    end.

terminate(_,#{actions := Actions}=S) ->
    Jobs=[{maps:get(monitor,J),maps:get(pid,J)} || J <- maps:values(Actions)]++
         [{Ref,maps:get(pid,J)} || {Ref,J} <- maps:to_list(maps:get(confirmations,S,#{}))],
    [exit(Pid,kill) || {_,Pid} <- Jobs],
    [receive {'DOWN',Ref,process,_,_} -> ok end || {Ref,_} <- Jobs],
    [try ba_audio_capture:stop(K) catch exit:_ -> ok end || K <- [microphone,broadcast]],
    case swarm_session_scope:whereis(ba_stream_host) of undefined -> ok;_ -> try ba_stream_host:stop() catch exit:_ -> ok end end,ok.
