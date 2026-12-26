%% Local app boundary. Consent is device-local; no remote caller can enable it.
-module(ba_device_state).
-export([configure/0,configure/1,snapshot/0,device_privileges/0]).
-ifdef(TEST).
-export([session_activity/3]).
-endif.
configure() ->
    case ba_settings:env("BA_PLATFORM") of
        "mac" -> configure(#{platform => mac});
        "ios" -> configure(#{platform => ios});
        "windows" -> configure(#{platform => windows});
        "android" -> configure(#{platform => android});
        _ -> ok
    end.
%% An Android app may run without the audio engine's library: then there is no
%% capture, and no audio Worker, so the speaker is reported as unsupported.
configure(#{platform := android}) ->
    Audio=ba_settings:env("BA_AUDIO_ENGINE_SOCKET")=/=false,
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

snapshot() ->
    {Public,_}=ba_authentication:identity(),Id=binary:encode_hex(Public),
    #{session := Session,connection := Connection,broadcast := Broadcast}=ba_join:published(),
    Config=ba_device_config:published(),
    Base=#{version => unicode:characters_to_binary(ba_settings:app(build,"unknown")),profile => session_control,device => Id,device_name => ba_device_label:local(Id),device_label => ba_device_label:display(ba_device_label:name()),session => Session,connection => Connection,contacts => maps:with([sessions],ba_settings:get(saved_sessions,#{sessions => #{}})),debug => ba_settings:get(debug,false)=:=true,live => #{microphone => ba_settings:get(mic_live,false)=:=true,muted => ba_settings:get(muted,false)=:=true},
        receptions => ba_reception:status(),
        default_reception => ba_invitation:default_reception(),
        configuration => Config,consent => (maps:get(consent,Config,#{}))#{broadcast => Broadcast},excluded => ba_exclusions:exclusions(),messages => [],devices => [],
        audio_diagnostics => ba_audio_diagnostics:options(),audio => #{},clock => #{state => idle},
        unavailable_capabilities => ba_audio_controls:unavailable(),
        session_volume => null},
    case maps:get(state,Session) of
        Transition when Transition=:=idle;Transition=:=joining;Transition=:=leaving;Transition=:=ending -> Base;
        _ ->
            Handler=ba_session_device_handler:published_status(),
            Audio=ba_stream_host:published_snapshot(),
            Clock=ba_response_time:clock_status(),
            LocalName=maps:get(<<"device_name">>,maps:get(capabilities,Handler,#{}),ba_device_label:local(Id)),
            Privileges=device_privileges(),Playback=ba_response_time:playback_states(),
            Paths=ba_direct_path:published_status(),Heard=ba_gossip_heard:heard(),Gossip=ba_gossip_heard:connections(),
            Ratings=ba_gossip:values(<<"rating">>),
            Activity=ba_gossip_heard:device_activity(),
            Peers=[P || P <- ba_direct_path:connected(),lists:member(P,maps:get(participants,Session,[]))],
            Live=maps:from_keys(Peers,true),
            Connected=lists:usort(maps:keys(Live)++ba_sessions:connected_peers(maps:get(session,Session,undefined))),
            Banned=lists:sort(ba_gossip:banned()),
            History=maps:from_keys(Connected,true),
            Shown=[D || D <- lists:usort(Connected++maps:keys(Paths)++maps:get(members,Session,[])),not lists:member(D,Banned)],
            %% Other Devices' names, playback-control offers and audio errors, read on demand.
            Facts=ba_device_facts:get(Shown--[Id]),
            Devices=[#{id => D,name => case D=:=Id of true -> LocalName;false -> maps:get(<<"name">>,maps:get(D,Facts,#{}),<<>>) end,
                local => D=:=Id,excluded => ba_exclusions:excluded(D),
                gossip => maps:get(D,Gossip,#{state => not_yet_connected}),
                gossip_activity => maps:get(D,Activity,unknown),
                %% How that Device says it is doing (ba_rating), as words; empty before it has said.
                rating => ba_rating:words(maps:get(D,Ratings,#{})),
                playback => maps:get(D,Playback,#{playing => false,failed => false}),
                has_error => maps:get(<<"audio_error">>,maps:get(D,Facts,#{}),false),
                %% always or ask when that Device takes playback requests, else null.
                playback_control => maps:get(<<"playback_control">>,maps:get(D,Facts,#{}),null),
                privileges => maps:get(D,Privileges,[]),
                requests => maps:get(D,maps:get(requests,Session,#{}),[]),
                %% The rows in this run's history use actual open links.
                state => case D=:=Id orelse is_map_key(D,Live) orelse
                        (not is_map_key(D,History) andalso (maps:get(state,maps:get(D,Paths,#{}),none)=:=connected
                            orelse maps:get(D,Heard,infinity)<10000)) of
                    true -> authorized;false -> disconnected end}
                || D <- Shown],
            SessionView=case Session of
                #{state := authorized} -> Session#{activity => session_activity(Peers,Handler,Audio,Devices)};
                _ -> Session
            end,
            LocalPlayback=case maps:get(unavailable_capabilities,Base) of
                #{<<"playback_control">> := _} -> null;
                _ -> maps:get(broadcast_incarnation,Audio,null)
            end,
            SessionVolume=case ba_session_volume:current() of none -> null;V -> V end,
            Base#{local_playback => LocalPlayback,device_name := LocalName,session := SessionView,handler => Handler,devices := Devices,audio := Audio,clock := Clock,
                session_volume => SessionVolume,
                connected_this_run => Connected--Banned,
                %% Banned for this Session (Unban lifts it); not in the Devices list.
                banned => Banned,
                %% Direct gossip paths per neighbour: state and datagrams received.
                direct => Paths,
                messages := ba_chat:history()}
    end.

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
    case {LocalBroadcast orelse ba_stream_host:on_air_offers(Audio)=/=[],Peers} of
        {true,_} -> on_air;
        {false,[]} -> empty;
        {false,_} -> quiet
    end.

%% Capabilities this platform's engine shell cannot provide, with the reason
%% shown to the user (#{<<"microphone">> | <<"broadcast">> => Text}).
device_privileges() ->
    maps:map(fun(_,Wires) -> ba_privileges:names(Wires) end,ba_session:published_privileges()).
