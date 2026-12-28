%% ON AIR capture: one local source (system audio or microphone) captured by the
%% Device's native audio engine and published as one stream. Erlang decides the
%% stream (SSRC, SRTP key) and its receivers; the engine captures, encodes and
%% sends. No audio crosses here. One process per kind; kinds run concurrently,
%% each as its own stream (receivers mix them). The platform lists its kinds in
%% ba_device_state:configure/1 (audio_capture_sources).
-module(ba_audio_capture).
-behaviour(gen_server).
-export([start/1,stop/1,stop_confirmed/1,status/1,speaker/2,start_link/1,unavailable/0,synth_play/3]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).


start(Kind) ->
    case supported(Kind) of
        false -> {error,reason(Kind)};
        true ->
            ok=ba_audio_sup:ensure_started(),
            case supervisor:start_child(swarm_session_scope:ref(ba_audio_sup),
                    #{id => name(Kind),start => {?MODULE,start_link,[Kind]},restart => temporary}) of
                {ok,P} -> gen_server:call(P,start);
                {error,{already_started,P}} -> gen_server:call(P,start);
                E -> E
            end
    end.
stop(Kind) -> case swarm_session_scope:whereis(name(Kind)) of undefined -> ok;P -> gen_server:call(P,stop) end.
stop_confirmed(Kind) ->
    case swarm_session_scope:whereis(name(Kind)) of undefined -> ok;P -> gen_server:call(P,stop_confirmed) end.
status(Kind) ->
    case {supported(Kind),swarm_session_scope:whereis(name(Kind))} of
        {false,_} -> #{state => unsupported,error => reason(Kind)};
        {true,undefined} -> #{state => stopped};
        {true,P} -> gen_server:call(P,status)
    end.
speaker(Kind,Enabled) when is_boolean(Enabled) ->
    case swarm_session_scope:whereis(name(Kind)) of
        undefined -> ok;
        P -> gen_server:call(P,{speaker,Enabled})
    end.
%% Tests: the broadcast's synth plays [{Hz,Ms}] once.
%% Start: {session_ns,N} or {in_ms,Ms} from now. Replies {ok,StartSessionNs}.
synth_play(Kind,Start,Signal) ->
    case swarm_session_scope:whereis(name(Kind)) of undefined -> {error,<<"Not on air.">>};P -> gen_server:call(P,{synth_play,Start,Signal}) end.
%% What this platform cannot send, with the reason shown to the user.
unavailable() -> maps:from_list([{atom_to_binary(K),reason(K)} || K <- [microphone,broadcast],not supported(K)]).

supported(Kind) -> lists:member(Kind,swarm_settings:app(audio_capture_sources,[])).
reason(microphone) -> <<"This Device cannot send its microphone.">>;
reason(broadcast) -> <<"This Device cannot share its system audio.">>.
name(broadcast) -> ba_audio_capture_broadcast;
name(microphone) -> ba_audio_capture_microphone.
source(broadcast) ->
    %% A headless regression uses the synth (the engine's local input) through
    %% the same on-air, permission and publication path.
    {case swarm_settings:app(broadcast_capture_source,<<"system">>) of <<"synth">> -> <<"local">>;Source -> Source end,
     <<"default-output">>,<<"System audio — FLAC"/utf8>>};
source(microphone) -> {<<"mic">>,<<"microphone">>,<<"Microphone — FLAC"/utf8>>}.

start_link(Kind) -> gen_server:start_link(swarm_session_scope:registration(name(Kind)),?MODULE,Kind,[]).
init(Kind) ->
    _=swarm_published_state:subscribe(silence),
    process_flag(trap_exit,true),{ok,#{kind => Kind,state => stopped,peers => #{}}}.

handle_call(Request,From,S) -> notify(S,on_call(Request,From,S)).
handle_info(Message,S) -> notify(S,on_info(Message,S)).

notify(Before,{reply,_,After}=Result) -> changed(Before,After),Result;
notify(Before,{noreply,After}=Result) -> changed(Before,After),Result;
notify(_,Result) -> Result.

changed(Before,After) ->
    case {maps:get(state,Before),maps:get(state,After),
          maps:get(speaker_open,Before,false),maps:get(speaker_open,After,false)} of
        {State,State,Open,Open} -> ok;
        _ -> swarm_published_state:notify(audio_input_changed)
    end.

on_call(start,{Caller,_},#{kind := Kind,state := stopped}=S) ->
    case swarm_device_permission:enter(Kind) of
        {ok,Token} ->
            Owners=lists:usort([Caller]++[P || Name <- [swarm_device_config,swarm_permission_pg],P <- [whereis(Name)],is_pid(P)]++
                [P || Name <- [swarm_join,ba_session_device_handler,ba_session_device_sup,ba_session_device_worker_sup],P <- [swarm_session_scope:whereis(Name)],is_pid(P)]),
            OwnerMonitors=maps:from_list([{monitor(process,P),P} || P <- Owners]),
            {ok,Engine}=ba_audio_engine:ensure(),
            EngineMonitor=monitor(process,Engine),
            Ssrc=rand:uniform(16#ffffffff),Key=crypto:strong_rand_bytes(30),
            {Engine_source,_,_}=source(Kind),
            %% The first start may wait for the OS permission prompt: never
            %% block the caller; publish once the engine confirms.
            %% The stream keeps the capture device's own rate (the reply's input_rate).
            Request=ba_audio_engine:send_command(Engine,#{op => start_capture,source => Engine_source,ssrc => Ssrc,key => Key}),
            erlang:send_after(250,self(),heartbeat),
            {reply,ok,S#{state := starting,request => Request,token => Token,owner_monitors => OwnerMonitors,engine_monitor => EngineMonitor,engine => Engine,
                ssrc => Ssrc,key => Key}};
        E -> {reply,E,S}
    end;
on_call(start,_,S) -> {reply,ok,S};
on_call(status,_,S) ->
    Status=maps:with([state,error],S),
    {reply,case maps:get(speaker_open,S,false) of true -> Status#{speaker => true};false -> Status end,S};
%% Not on an iPhone: ReplayKit does not silence the app it captures, so the
%% phone already plays the original and its own broadcast would echo it.
on_call({speaker,true},_,#{kind := broadcast}=S) ->
    case swarm_settings:env("BA_PLATFORM") of
        "ios" -> {reply,ok,S};
        _ -> {reply,ok,maybe_start_speaker(S#{speaker_wanted => true})}
    end;
on_call({speaker,false},_,#{kind := broadcast}=S) ->
    {reply,ok,stop_local_speaker(S#{speaker_wanted => false})};
on_call({speaker,_},_,S) -> {reply,ok,S};
on_call({stream,kind},_,#{kind := Kind}=S) -> {reply,{ok,Kind},S};
on_call({stream,describe},_,#{started := true,engine := Engine,ssrc := Ssrc,rate := Rate}=S) ->
    {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Engine,#{op => capture_index,ssrc => Ssrc}),
    {reply,{ok,#{ssrc => Ssrc,key => maps:get(key,S),rate => Rate,packet_index => Index,position => Position}},S};
on_call({stream,describe},_,S) -> {reply,{error,capture_starting},S};
%% A listener's route can change just as the capture stops: nothing is left to route.
on_call({stream,{add_peers,_,_}},_,S) when not is_map_key(engine,S) -> {reply,ok,S};
on_call({stream,{add_peers,Media,Peers}},_,#{peers := Known}=S) ->
    Monitors=maps:get(peer_monitors,S,#{}),
    NextMonitors=case maps:is_key(Media,Monitors) of true -> Monitors;false -> Monitors#{Media => monitor(process,Media)} end,
    Next=S#{peers := Known#{Media => Peers},peer_monitors => NextMonitors},
    {reply,route(Next),Next};
on_call(stop,_,S) -> {reply,ok,stop_capture(S)};
on_call(stop_confirmed,_,S) ->
    {Result,Next}=stop_capture_result(S),
    {reply,Result,Next};
on_call({revoke_permissions,_},_,S) -> {reply,ok,stop_capture(S)};
on_call({synth_play,Start,Signal},_,#{synth := Synth,engine := Engine}=S) ->
    {reply,ba_synth:play_at(Synth,Engine,Start,Signal),S};
on_call({synth_play,_,_},_,S) -> {reply,{error,<<"This broadcast has no synth.">>},S};
on_call(_,_,S) -> {reply,{error,capture_not_running},S}.
handle_cast(_,S) -> {noreply,S}.

on_info({published_state,_,silence,Target},#{kind := Kind}=S)
        when Target=:= <<"all">>;Target=:= <<"microphones">>,Kind=:=microphone;
             Target=:= <<"broadcasts">>,Kind=:=broadcast ->
    {noreply,stop_capture(S)};
on_info(Message,#{request := Request,kind := Kind}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> info(Message,S);
        {reply,{ok,#{input_rate := Rate}=Reply}} ->
            case ba_synth:start_for(Reply) of
                error -> {noreply,(stop_capture(maps:remove(request,S)))#{state := error,error => <<"The synth could not start.">>}};
                Synth ->
                    D=#{sample_rate => Rate,channel_count => 2,clock => swarm_clock:id()},
                    {_,Key,Name}=source(Kind),
                    %% Before anyone can hear it.
                    ok=ba_session_volume:start_at(round(100*maps:get(own_volume,Reply,1))),
                    {ok,Source}=ba_audio:publish(#{source_key => Key,name => Name,profiles => #{channel => D}},self()),
                    Ref=monitor(process,Source),
                    {noreply,maps:merge((maps:remove(request,S))#{state := running,source => Source,source_monitor => Ref,
                        source_clock => maps:get(clock,D),rate => Rate},Synth)}
            end;
        {reply,{error,Text}} -> {noreply,(clear(maps:remove(request,S)))#{state := error,error => Text}};
        {error,{Reason,_}} -> {stop,{audio_engine,Reason},maps:remove(request,S)}
    end;
on_info(Message,#{speaker_request := {Request,Delay}}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> info(Message,S);
        {reply,{ok,_}} -> {noreply,(maps:remove(speaker_request,S))#{speaker_open => true,speaker_delay => Delay}};
        {reply,{error,_}} -> {noreply,maps:remove(speaker_request,S)};
        {error,{Reason,_}} -> {stop,{audio_engine,Reason},maps:remove(speaker_request,S)}
    end;
on_info(Message,S) -> info(Message,S).

%% The first frames are on the Session timeline: receivers can be told where.
info({ba_audio_engine,Engine,#{event := <<"capture_started">>}},#{engine := Engine}=S) ->
    {noreply,maybe_start_speaker(S#{started => true})};
%% The captured output is no longer the default. Stop; still on air, the audio
%% Worker starts a new stream on the new output (its rate may differ).
info({ba_audio_engine,Engine,#{event := <<"capture_output_changed">>}},#{engine := Engine,kind := broadcast,state := State}=S)
        when State=:=running;State=:=starting ->
    logger:notice("Default output changed: restarting system audio capture"),
    {noreply,stop_capture(S)};
info(heartbeat,#{kind := Kind,state := State,token := Token}=S) when State=:=running;State=:=starting ->
    case swarm_device_permission:valid(Kind,Token) of
        false -> {stop,consent_revoked,stop_capture(S)};
        true ->
            erlang:send_after(250,self(),heartbeat),
            Clock=swarm_clock:id(),
            Next=case Clock=:=maps:get(source_clock,S,Clock) of
                true -> S;
                false -> ok=ba_audio:rebind(maps:get(source,S),Clock),S#{source_clock := Clock}
            end,
            {noreply,follow_speaker_delay(maybe_start_speaker(Next))}
    end;
info({'DOWN',Ref,process,Pid,_},#{peers := Peers,peer_monitors := Monitors}=S) when is_map_key(Pid,Peers) ->
    case maps:find(Pid,Monitors) of
        {ok,Ref} ->
            Next=S#{peers := maps:remove(Pid,Peers),peer_monitors := maps:remove(Pid,Monitors)},
            route(Next),{noreply,Next};
        _ -> {noreply,S}
    end;
info({'EXIT',Synth,_},#{synth := Synth}=S) ->
    {noreply,(stop_capture(maps:remove(synth,S)))#{state := error,error => <<"The synth stopped.">>}};
info({'DOWN',Ref,process,Engine,_},#{engine := Engine,engine_monitor := Ref}=S) ->
    unpublish(S),{noreply,(clear(S))#{state := error,error => <<"The audio engine stopped; see chat for its report.">>}};
%% Its owner stopped (a Session ending, a stream closing): an orderly stop, not
%% a crash, so OTP reports nothing; debug only.
info({'DOWN',Ref,process,_,_},#{source_monitor := Ref}=S) ->
    {stop,{shutdown,owner_down},stop_capture(S)};
info({'DOWN',Ref,process,Pid,_},S) ->
    case maps:find(Ref,maps:get(owner_monitors,S,#{})) of
        {ok,Pid} -> {stop,{shutdown,owner_down},stop_capture(S)};
        _ -> {noreply,S}  % a removed peer/previous capture is not an owner
    end;
info(_,S) -> {noreply,S}.

terminate(_,S) -> stop_capture(S),ok.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([kind,state,ssrc],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% Every receiver's ICE connection; the engine sends each packet on all of them.
route(#{engine := Engine,ssrc := Ssrc,peers := Peers}) ->
    {ok,_}=ba_audio_engine:command(Engine,(ba_media_session:route_conns(Peers))#{op => route,ssrc => Ssrc}),ok.

stop_capture(S) -> element(2,stop_capture_result(S)).
stop_capture_result(#{state := State,engine := Engine}=S0) when State=:=running;State=:=starting ->
    S=stop_local_speaker(S0),
    Result=try ba_audio_engine:command(Engine,#{op => stop_capture,ssrc => maps:get(ssrc,S)},2000) of
        {ok,_} -> ok;
        _ -> {error,<<"The audio engine did not confirm that capture stopped.">>}
    catch exit:_ -> {error,<<"The audio engine did not confirm that capture stopped.">>} end,
    unpublish(S),{Result,(clear(S))#{state := stopped}};
%% A controller can disappear before a host refresh stops this capture. Clear
%% the error as well, so the existing intent can start on the replacement host.
stop_capture_result(#{state := error}=S) -> {ok,maps:remove(error,(clear(S))#{state := stopped})};
stop_capture_result(S) -> {ok,S}.
%% An on-air Device with its speaker on plays its own broadcast through the
%% normal receive buffer at Session time. Never its own microphone: the speaker
%% would feed it (the engine refuses that too).
maybe_start_speaker(#{kind := broadcast,state := running,started := true,speaker_wanted := true,
        engine := Engine,ssrc := Ssrc,rate := Rate,key := Key}=S)
        when not is_map_key(speaker_open,S),not is_map_key(speaker_request,S) ->
    {ok,#{packet_index := Index,position := Position}}=ba_audio_engine:command(Engine,#{op => capture_index,ssrc => Ssrc}),
    Stream=#{ssrc => Ssrc,rate => Rate,position => Position,key => Key,gain => 1.0,packet_index => Index},
    case ba_speaker:start(Engine,Stream) of
        waiting -> S;
        Pending -> S#{speaker_request => Pending}
    end;
maybe_start_speaker(S) -> S.
follow_speaker_delay(#{speaker_open := true,speaker_delay := Old,engine := Engine,ssrc := Ssrc}=S) ->
    case ba_speaker:follow(Engine,Ssrc,Old) of
        {New,_} -> S#{speaker_delay := New};
        unchanged -> S
    end;
follow_speaker_delay(S) -> S.
stop_local_speaker(S) ->
    Active=is_map_key(speaker_open,S) orelse is_map_key(speaker_request,S),
    case maps:find(speaker_request,S) of {ok,{Request,_}} -> _=gen_server:receive_response(Request,0);error -> ok end,
    case {Active,maps:find(engine,S),maps:find(ssrc,S)} of
        {true,{ok,Engine},{ok,Ssrc}} -> ba_speaker:stop(Engine,Ssrc,undefined);
        _ -> ok
    end,
    maps:without([speaker_open,speaker_delay,speaker_request],S).
%% The publication can be waiting for this capture's stream metadata.
%% Native capture already stopped, so do not wait for the publication to exit.
unpublish(#{source := Source,source_monitor := Ref}) ->
    demonitor(Ref,[flush]),gen_server:cast(Source,{withdraw,self()});
unpublish(_) -> ok.
clear(S) ->
    Refs=maps:keys(maps:get(owner_monitors,S,#{}))++maps:values(maps:get(peer_monitors,S,#{}))++
         [Ref || Key <- [engine_monitor,source_monitor],{ok,Ref} <- [maps:find(Key,S)]],
    [demonitor(Ref,[flush]) || Ref <- Refs],
    case maps:find(request,S) of {ok,Request} -> _=gen_server:receive_response(Request,0);error -> ok end,
    case maps:find(speaker_request,S) of {ok,{SpeakerRequest,_}} -> _=gen_server:receive_response(SpeakerRequest,0);error -> ok end,
    case maps:find(synth,S) of {ok,Synth} -> unlink(Synth),exit(Synth,shutdown);error -> ok end,
    (maps:without([engine,engine_monitor,ssrc,key,started,rate,source,source_monitor,source_clock,token,synth,
                   owners,owner_monitors,peer_monitors,request,speaker_open,speaker_delay,speaker_request,speaker_wanted],S))#{peers := #{}}.
