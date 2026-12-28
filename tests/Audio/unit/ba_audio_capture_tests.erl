-module(ba_audio_capture_tests).
-include_lib("eunit/include/eunit.hrl").

%% A native start refusal arrives after start/1 has replied. The Session must
%% be told, and stopping that failed start must not stop a nonexistent stream.
async_start_failure_notifies_and_stops_cleanly_test() ->
    Parent=self(),
    Engine=spawn(fun() ->
        receive {'$gen_call',From,{command,start}} -> gen_server:reply(From,{error,<<"Install the audio driver.">>}) end,
        receive {'$gen_call',_,_} -> Parent ! unexpected_engine_stop end
    end),
    listen(),
    try
        Request=gen_server:send_request(Engine,{command,start}),
        S=#{kind => broadcast,state => starting,request => Request,engine => Engine,ssrc => 123,peers => #{}},
        Message=receive {[alias|_],_}=M -> M after 1000 -> error(no_start_reply) end,
        {noreply,Failed}=ba_audio_capture:handle_info(Message,S),
        ?assertMatch(#{state := error,error := <<"Install the audio driver.">>},Failed),
        receive {published_state,_,audio_input_changed,_} -> ok after 1000 -> error(no_failure_notification) end,
        {reply,ok,Stopped}=ba_audio_capture:handle_call(stop_confirmed,undefined,Failed),
        ?assertMatch(#{state := stopped},Stopped),
        receive {published_state,_,audio_input_changed,_} -> ok after 1000 -> error(no_stop_notification) end,
        receive unexpected_engine_stop -> error(stopped_a_failed_capture) after 0 -> ok end
    after unlisten(),exit(Engine,kill) end.

async_speaker_reply_notifies_once_test() ->
    Engine=spawn(fun() -> receive {'$gen_call',From,start} -> gen_server:reply(From,{ok,#{}}) end end),
    listen(),
    try
        Request=gen_server:send_request(Engine,start),
        S=#{kind => broadcast,state => running,speaker_request => {Request,200},peers => #{}},
        Message=receive {[alias|_],_}=M -> M after 1000 -> error(no_speaker_reply) end,
        {noreply,Playing}=ba_audio_capture:handle_info(Message,S),
        ?assertMatch(#{speaker_open := true,speaker_delay := 200},Playing),
        receive {published_state,_,audio_input_changed,_} -> ok after 1000 -> error(no_speaker_notification) end,
        ?assertEqual({noreply,Playing},ba_audio_capture:handle_info(unrelated,Playing)),
        receive {published_state,_,audio_input_changed,_} -> error(duplicate_notification) after 0 -> ok end
    after unlisten(),exit(Engine,kill) end.

%% A peer disappearing after a confirmed stop is no longer an owner event.
confirmed_stop_removes_previous_monitors_test() ->
    check_capture_stop(fun(S) -> {reply,ok,Stopped}=ba_audio_capture:handle_call(stop_confirmed,undefined,S),Stopped end).

silence_stops_live_capture_test() ->
    check_capture_stop(fun(S) ->
        {noreply,S}=ba_audio_capture:handle_info({published_state,undefined,silence,<<"microphones">>},S),
        {noreply,Stopped}=ba_audio_capture:handle_info({published_state,undefined,silence,<<"all">>},S),
        Stopped
    end).

check_capture_stop(Stop) ->
    Engine=spawn(fun Loop() -> receive {'$gen_call',From,{command,_}} -> gen_server:reply(From,{ok,#{}}),Loop() end end),
    Peer=spawn(fun() -> receive stop -> ok end end),
    Source=spawn(fun() -> receive {'$gen_cast',{withdraw,_}} -> ok end end),
    EngineRef=monitor(process,Engine),PeerRef=monitor(process,Peer),SourceRef=monitor(process,Source),
    OwnerRef=monitor(process,self()),
    S=#{kind => broadcast,state => running,engine => Engine,engine_monitor => EngineRef,
        ssrc => 123,source => Source,source_monitor => SourceRef,
        owner_monitors => #{OwnerRef => self()},peer_monitors => #{Peer => PeerRef},peers => #{Peer => [1]}},
    try
        Stopped=Stop(S),
        ?assertMatch(#{state := stopped,peers := #{}},Stopped),
        ?assertEqual(false,maps:is_key(engine_monitor,Stopped)),
        ?assertEqual(false,maps:is_key(owner_monitors,Stopped)),
        ?assertEqual(false,maps:is_key(peer_monitors,Stopped)),
        ?assertEqual({noreply,Stopped},ba_audio_capture:handle_info({'DOWN',PeerRef,process,Peer,normal},Stopped)),
        ?assertEqual({noreply,Stopped},ba_audio_capture:handle_info({'DOWN',SourceRef,process,Source,normal},Stopped)),
        %% Native's old capture-started event must not restart this capture.
        ?assertEqual({noreply,Stopped},ba_audio_capture:handle_info({ba_audio_engine,Engine,#{event => <<"capture_started">>}},Stopped))
    after
        [demonitor(R,[flush]) || R <- [EngineRef,PeerRef,SourceRef,OwnerRef]],
        [exit(P,kill) || P <- [Engine,Peer,Source]]
    end.

only_current_owner_monitor_stops_capture_test() ->
    Ref=make_ref(),S=#{kind => broadcast,state => stopped,peers => #{},owner_monitors => #{Ref => self()}},
    ?assertEqual({noreply,S},ba_audio_capture:handle_info({'DOWN',make_ref(),process,self(),normal},S)),
    ?assertEqual({stop,{shutdown,owner_down},S},ba_audio_capture:handle_info({'DOWN',Ref,process,self(),normal},S)).

stop_after_engine_failure_can_start_on_a_replacement_host_test() ->
    S=#{kind => broadcast,state => error,error => <<"old engine stopped">>,peers => #{}},
    {reply,ok,Stopped}=ba_audio_capture:handle_call(stop,undefined,S),
    ?assertMatch(#{state := stopped,peers := #{}},Stopped),
    ?assertNot(maps:is_key(error,Stopped)).

%% A synth that exits ends its capture: the engine slot stops and the error shows.
synth_exit_stops_capture_test() ->
    Engine=spawn(fun Loop() -> receive {'$gen_call',From,{command,_}} -> gen_server:reply(From,{ok,#{}}),Loop() end end),
    Source=spawn(fun() -> receive {'$gen_cast',{withdraw,_}} -> ok end end),
    Synth=spawn(fun() -> receive stop -> ok end end),
    SourceRef=monitor(process,Source),
    S=#{kind => broadcast,state => running,engine => Engine,ssrc => 123,synth => Synth,
        source => Source,source_monitor => SourceRef,peers => #{}},
    try
        {noreply,Stopped}=ba_audio_capture:handle_info({'EXIT',Synth,{synth_exited,1}},S),
        ?assertMatch(#{state := error,error := <<"The synth stopped.">>},Stopped),
        ?assertNot(maps:is_key(synth,Stopped))
    after
        [exit(P,kill) || P <- [Engine,Source,Synth]]
    end.

%% Stopping the capture stops its synth.
stop_ends_synth_test() ->
    Engine=spawn(fun Loop() -> receive {'$gen_call',From,{command,_}} -> gen_server:reply(From,{ok,#{}}),Loop() end end),
    Synth=spawn(fun() -> receive stop -> ok end end),
    Ref=monitor(process,Synth),
    S=#{kind => broadcast,state => running,engine => Engine,ssrc => 123,synth => Synth,peers => #{}},
    try
        {reply,ok,Stopped}=ba_audio_capture:handle_call(stop,undefined,S),
        ?assertMatch(#{state := stopped},Stopped),
        receive {'DOWN',Ref,process,Synth,Reason} -> ?assertEqual(shutdown,Reason) after 1000 -> ?assert(false) end
    after
        exit(Engine,kill)
    end.

%% A Device plays its own system audio, never its own microphone (feedback).
own_microphone_is_never_played_test() ->
    Parent=self(),
    Engine=spawn(fun Loop() -> receive {'$gen_call',From,{command,C}} -> Parent ! {command,C},gen_server:reply(From,{ok,#{}}),Loop() end end),
    S=#{kind => microphone,state => running,engine => Engine,ssrc => 123,rate => 48000,key => <<>>,peers => #{}},
    try
        ?assertEqual({reply,ok,S},ba_audio_capture:handle_call({speaker,true},undefined,S)),
        %% Not even if something else asked for it.
        Asked=S#{speaker_wanted => true},
        ?assertEqual({noreply,Asked#{started => true}},
                     ba_audio_capture:handle_info({ba_audio_engine,Engine,#{event => <<"capture_started">>}},Asked)),
        receive {command,C} -> error({engine_asked,C}) after 100 -> ok end
    after exit(Engine,kill) end.

%% A new default output ends the system capture without an error, so the audio
%% Worker (told by the notification) starts the next one. A microphone goes on.
output_change_stops_only_the_system_capture_test() ->
    Parent=self(),
    Engine=spawn(fun Loop() -> receive {'$gen_call',From,{command,C}} -> Parent ! {command,C},gen_server:reply(From,{ok,#{}}),Loop() end end),
    S=#{kind => broadcast,state => running,engine => Engine,ssrc => 123,peers => #{}},
    Event={ba_audio_engine,Engine,#{event => <<"capture_output_changed">>}},
    listen(),
    try
        Mic=S#{kind := microphone},
        ?assertEqual({noreply,Mic},ba_audio_capture:handle_info(Event,Mic)),
        {noreply,Stopped}=ba_audio_capture:handle_info(Event,S),
        ?assertMatch(#{state := stopped},Stopped),
        ?assertNot(maps:is_key(error,Stopped)),
        receive {command,C} -> ?assertMatch(#{op := stop_capture,ssrc := 123},C) after 1000 -> error(capture_not_stopped) end,
        receive {published_state,_,audio_input_changed,_} -> ok after 1000 -> error(no_notification) end,
        ?assertEqual({noreply,Stopped},ba_audio_capture:handle_info(Event,Stopped))
    after unlisten(),exit(Engine,kill) end.

%% Stand in for the Device handler: receive the parts' audio_input_changed
%% events (swarm_published_state:notify/1).
%% Stops the pg scope again if it started it, so later tests start their own.
listen() ->
    case pg:start(swarm_published_state) of {ok,Pg} -> put(started_pg,Pg);{error,{already_started,_}} -> ok end,
    ok=pg:join(swarm_published_state,{swarm_session_scope:current(),audio_input_changed},self()).
unlisten() ->
    _=pg:leave(swarm_published_state,{swarm_session_scope:current(),audio_input_changed},self()),
    case erase(started_pg) of undefined -> ok;Pg -> gen_server:stop(Pg) end.

%% Going off air while a listener's route changes must not take the audio worker down.
route_after_stop_test() ->
    Stopped=#{kind => broadcast,state => stopped,peers => #{}},
    ?assertEqual({reply,ok,Stopped},ba_audio_capture:handle_call({stream,{add_peers,self(),[{standby,27}]}},{self(),make_ref()},Stopped)).
