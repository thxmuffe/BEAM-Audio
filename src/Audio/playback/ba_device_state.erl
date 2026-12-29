%% Local app boundary. Consent is device-local; no remote caller can enable it.
-module(ba_device_state).
-behaviour(swarm_device_state).
-export([configure/0,configure/1,snapshot/0]).
-ifdef(TEST).
-export([session_activity/3]).
-endif.
configure() ->
    case swarm_settings:env("BA_PLATFORM") of
        "mac" -> configure(#{platform => mac});
        "ios" -> configure(#{platform => ios});
        "windows" -> configure(#{platform => windows});
        "android" -> configure(#{platform => android});
        _ -> ok
    end.
%% An Android app may run without the audio engine's library: then there is no
%% capture, and no audio Worker, so the speaker is reported as unsupported.
configure(#{platform := android}) ->
    Audio=swarm_settings:env("BA_AUDIO_ENGINE_SOCKET")=/=false,
    application:set_env(ba_device,audio_automation,Audio),
    application:set_env(ba_device,audio_capture_sources,[microphone || Audio]);
configure(#{platform := Platform}) ->
    %% The native audio engine is the only audio path. What each platform's
    %% engine shell can capture. iPhone system audio arrives through a system
    %% broadcast the person starts (the app's broadcast upload extension);
    %% Windows system audio is process loopback.
    Sources=case Platform of
        _ when Platform=:=mac;Platform=:=ios;Platform=:=windows -> [broadcast,microphone];
        _ -> []
    end,
    application:set_env(ba_device,audio_automation,true),
    application:set_env(ba_device,audio_capture_sources,Sources).

%% One published join view for both the network rows and local consent.
snapshot() ->
    #{consent := SessionConsent}=Join=swarm_join:published(),
    Broadcast=maps:get(broadcast,SessionConsent,false),
    Network=swarm_device_state:network(Join),
    Config=swarm_device_config:published(),
    Base=Network#{profile => session_control,
        live => #{microphone => swarm_settings:get(mic_live,false)=:=true,muted => swarm_settings:get(muted,false)=:=true,
            bridge => ba_stream_bridge:enabled(),reach => ba_stream_bridge:reach()},
        configuration => Config,consent => (maps:get(consent,Config,#{}))#{broadcast => Broadcast},
        audio_diagnostics => ba_audio_diagnostics:options(),audio => #{},clock => #{state => idle},
        unavailable_capabilities => ba_audio_controls:unavailable(),session_volume => null},
    case maps:take(connected_neighbours,Base) of
        error -> Base;
        {Peers,View} -> with_audio(Peers,View)
    end.

with_audio(Peers,#{device := Id,session := Session,devices := Rows}=Base) ->
    Handler=ba_session_device_handler:published_status(),
    Audio=ba_stream_host:published_snapshot(),
    Clock=ba_response_time:clock_status(),
    LocalName=maps:get(<<"device_name">>,maps:get(capabilities,Handler,#{}),maps:get(device_name,Base)),
    Playback=ba_response_time:playback_states(),
    Ratings=swarm_gossip:values(<<"rating">>),
    Facts=swarm_device_facts:get([D || #{id := D,local := false} <- Rows]),
    Devices=[Row#{name => case D=:=Id of true -> LocalName;false -> maps:get(<<"name">>,maps:get(D,Facts,#{}),<<>>) end,
        rating => ba_rating:words(maps:get(D,Ratings,#{})),
        playback => maps:get(D,Playback,#{playing => false,failed => false}),
        has_error => maps:get(<<"audio_error">>,maps:get(D,Facts,#{}),false),
        playback_control => maps:get(<<"playback_control">>,maps:get(D,Facts,#{}),null)}
        || #{id := D}=Row <- Rows],
    SessionView=case Session of
        #{state := authorized} -> Session#{activity => session_activity(Peers,Handler,Audio,Devices)};
        _ -> Session
    end,
    LocalPlayback=case maps:get(unavailable_capabilities,Base) of
        #{<<"playback_control">> := _} -> null;
        _ -> maps:get(broadcast_incarnation,Audio,null)
    end,
    SessionVolume=case ba_session_volume:current() of none -> null;V -> V end,
    Base#{local_playback => LocalPlayback,device_name := LocalName,session := SessionView,
          handler => Handler,devices := Devices,audio := Audio,clock := Clock,session_volume := SessionVolume}.

%% An Inspector without a stream host still receives publication gossip.
session_activity(Peers,Handler,Audio,Devices) when map_size(Audio)=:=0 ->
    Recent=[D || #{id := D,local := false,state := authorized,gossip_activity := recent} <- Devices],
    case ba_stream_host:broadcast_announced(Recent) of
        true -> on_air;
        false -> session_activity(Peers,Handler,Audio)
    end;
session_activity(Peers,Handler,Audio,_) -> session_activity(Peers,Handler,Audio).

%% This Device's view of the Session. Remembered contacts and the local
%% Device do not count as neighbours. A broadcast takes priority.
session_activity(Peers,Handler,Audio) ->
    LocalBroadcast=case Handler of
        #{audio := #{broadcast := #{state := running}}} -> true;
        _ -> false
    end,
    case {LocalBroadcast orelse ba_stream_bridge:on_air(Audio)=/=[],Peers} of
        {true,_} -> on_air;
        {false,[]} -> empty;
        {false,_} -> quiet
    end.
