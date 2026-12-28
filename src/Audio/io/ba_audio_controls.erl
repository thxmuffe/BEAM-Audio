%% Audio command intent and completion are separate from transport and meters.
-module(ba_audio_controls).
-export([submit/3,current/2,published/0,apply_request/2,confirm_mute/0,
         accept/4,applied/4,finished/4,observed/2,worker_down/1,view/1]).
-export([consent/0,capability/2,unavailable/0]).

%% What this Device's owner allows its audio to do. Device-local: no remote
%% caller can enable it.
consent() ->
    case swarm_device_config:published() of
        #{consent := Consent} -> Consent#{broadcast => maps:get(broadcast,maps:get(consent,swarm_join:published()),false)};
        _ -> #{speaker => false,microphone => false,broadcast => false,
               calibrate_microphone => false,calibrate_speaker => false,dsp => false}
    end.
capability(broadcast,B) when is_boolean(B) -> ba_session_policy:broadcast(B);
capability(Key,B) when (Key=:=speaker orelse Key=:=microphone),is_boolean(B) ->
    swarm_device_config:change(#{Key => B},#{});
capability(_,_) -> {error,invalid_capability}.

%% What this Device cannot do here, with why: capture sources the platform
%% lacks, and playback control (track control drives Music on a Mac; an
%% iPhone shares audio but cannot).
unavailable() ->
    Capture=ba_audio_capture:unavailable(),
    Audio=case swarm_settings:app(audio_automation,true) of
        false -> Capture#{<<"speaker">> => <<"This Device cannot play sound.">>};
        _ -> Capture
    end,
    case {os:type(),swarm_settings:env("BA_PLATFORM","")=/="ios",maps:is_key(<<"broadcast">>,Audio)} of
        {{unix,darwin},true,false} -> Audio;
        _ -> Audio#{<<"playback_control">> => <<"Playback control is available when broadcasting Music on macOS.">>}
    end.

submit(Control,Desired,Id) ->
    case swarm_session_scope:whereis(ba_session_device_handler) of
        undefined -> {error,audio_controls_unavailable};
        Handler ->
            Deadline=erlang:monotonic_time(millisecond)+2000,
            gen_server:call(Handler,{audio_control,Control,Desired,Id,Deadline},2000)
    end.

published() ->
    swarm_published_state:get(ba_audio_control_state,[],#{}).

current(Control,Id) ->
    case maps:get(Control,maps:get(current,published(),#{}),undefined) of
        #{request_id := Id,state := pending} -> true;
        _ -> false
    end.

%% Executed by the audio worker after acceptance. The settings and capture
%% owners still enforce the same consent and persistence rules.
apply_request(broadcast,true) -> capability(broadcast,true);
apply_request(broadcast,false) ->
    %% Revoking first can make the capture heartbeat exit while this command
    %% waits for confirmation. Always revoke, including after a failed stop.
    try ba_audio_capture:stop_confirmed(broadcast)
    after ok=capability(broadcast,false) end;
apply_request(microphone,Desired) ->
    ok=swarm_device_config:take_control(microphone,Desired),
    ok=swarm_settings:put(mic_live,Desired),
    stop_capture(microphone,Desired);
apply_request(speaker,Desired) ->
    ok=swarm_device_config:take_control(speaker,Desired),
    ok=swarm_settings:put(muted,not Desired).

stop_capture(_,true) -> ok;
stop_capture(Kind,false) -> ba_audio_capture:stop_confirmed(Kind).

%% Stream workers stop in their own mailboxes. Confirm in the command job
%% until the engine has processed the stops, without holding the audio worker.
confirm_mute() -> confirm_mute(erlang:monotonic_time(millisecond)+2000).
confirm_mute(Deadline) ->
    case swarm_session_scope:whereis(ba_audio_engine) of
        undefined -> completed;
        Engine ->
            Remaining=Deadline-erlang:monotonic_time(millisecond),
            case Remaining>0 of
                true ->
                    try ba_audio_engine:command(Engine,#{op => status},min(500,Remaining)) of
                        {ok,#{speakers := []}} -> completed;
                        _ -> timer:sleep(min(50,Remaining)),confirm_mute(Deadline)
                    catch exit:_ -> mute_unconfirmed() end;
                false -> mute_unconfirmed()
            end
    end.
mute_unconfirmed() -> {failed,<<"The audio engine did not confirm that the speaker muted.">>}.

outcome(_,_,#{state := State,error := Error}) when State=:=error;State=:=unsupported ->
    {failed,Error};
outcome(_,_,#{state := unsupported}) -> {failed,audio_unavailable};
outcome(speaker,true,#{state := ready}) -> completed;
outcome(_,true,#{state := running}) -> completed;
outcome(speaker,false,_) -> pending;
outcome(_,false,#{state := disabled}) -> completed;
outcome(_,_,_) -> pending.

accept(Control,Desired,Id,S) ->
    Current=maps:get(current,S,#{}),History=maps:get(history,S,[]),
    case [R || #{request_id := Seen}=R <- maps:values(Current)++History,Seen=:=Id] of
        [#{control := Control,desired := Desired}=Existing] -> {known,public(Existing)};
        [_] -> {error,audio_control_id_conflict};
        [] ->
            Request=#{control => Control,desired => Desired,request_id => Id,state => pending,applied => false},
            Previous=case maps:find(Control,Current) of
                {ok,#{state := pending}=Row} -> [Row#{state := superseded}|History];
                {ok,Row} -> [Row|History];
                error -> History
            end,
            {new,public(Request),#{current => Current#{Control => Request},history => lists:sublist(Previous,16)}}
    end.

applied(Control,Id,ok,S) ->
    edit(Control,Id,fun(Row) -> Row#{applied := true} end,S);
applied(Control,Id,{error,Reason},S) ->
    finished(Control,Id,{failed,Reason},S).

finished(Control,Id,Result,S) -> edit(Control,Id,fun(Row) -> settle(Result,Row) end,S).

observed(Audio,#{current := Current}=S) ->
    S#{current := maps:map(fun
        (Control,#{state := pending,applied := true,desired := Desired}=Row) ->
            settle(outcome(Control,Desired,maps:get(Control,Audio,#{})),Row);
        (_,Row) -> Row
    end,Current)};
observed(_,S) -> S.

worker_down(#{current := Current}=S) ->
    S#{current := maps:map(fun
        (_,#{state := pending}=Row) -> settle({failed,audio_worker_stopped},Row);
        (_,Row) -> Row
    end,Current)};
worker_down(S) -> S.

view(S) ->
    #{current => maps:map(fun(_,Row) -> public(Row) end,maps:get(current,S,#{})),
      history => [public(Row) || Row <- maps:get(history,S,[])]}.

public(Row) -> maps:remove(applied,Row).

edit(Control,Id,Fun,#{current := Current}=S) ->
    case maps:get(Control,Current,undefined) of
        #{request_id := Id,state := pending}=Row -> S#{current := Current#{Control := Fun(Row)}};
        _ -> S
    end;
edit(_,_,_,S) -> S.

settle(pending,Row) -> Row;
settle(completed,Row) -> Row#{state := completed};
settle({failed,Reason},Row) -> Row#{state := failed,error => error_text(Reason)}.

error_text(Reason) when is_binary(Reason) -> Reason;
error_text(audio_worker_stopped) -> <<"The audio worker stopped before confirming the change.">>;
error_text(audio_control_timed_out) -> <<"An audio control operation timed out.">>;
error_text(audio_control_failed) -> <<"The audio worker could not apply the control.">>;
error_text(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
error_text(_) -> <<"The audio control failed.">>.
