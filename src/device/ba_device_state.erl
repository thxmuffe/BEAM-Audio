%% Local app boundary. Consent is device-local; no remote caller can enable it.
-module(ba_device_state).
-export([configure/0,configure/1,consent/0,capability/2,snapshot/0,exclude/2,excluded/1,blocked/1,contract/3,
         device_privileges/0]).
%% Also read by ba_session_device_handler: what this Device takes requests for.
-export([unavailable_capabilities/0]).
-ifdef(TEST).
-export([session_activity/3]).
-endif.
configure() ->
    case ba_settings:env("BA_PLATFORM") of
        "mac" -> configure(#{platform => mac});
        "ios" -> configure(#{platform => ios});
        "windows" -> configure(#{platform => windows});
        _ -> ok
    end.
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

consent() ->
    case ba_session_scope:whereis(ba_device_config) of
        undefined -> #{speaker => false,microphone => false,broadcast => false,calibrate_microphone => false,calibrate_speaker => false,dsp => false};
        _ -> C=ba_device_config:consent(),
             B=try ba_join:broadcast() catch exit:_ -> false end,C#{broadcast => B}
    end.
capability(broadcast,B) when is_boolean(B) -> ba_join:broadcast(B);
capability(Key,B) when (Key=:=speaker orelse Key=:=microphone),is_boolean(B) ->
    ba_device_config:change(#{Key => B},#{});
capability(_,_) -> {error,invalid_capability}.
exclusions() -> ba_device_store:load(session_exclusions,[]).
excluded(Peer) -> lists:member(Peer,exclusions()).
%% Nothing is exchanged with a Device this one excluded or the Session banned.
blocked(Peer) -> excluded(Peer) orelse ba_gossip:banned(Peer).
exclude(Peer,B) when is_boolean(B) ->
    {Public,_}=ba_authentication:identity(),Self=binary:encode_hex(Public),
    %% Excluded: this Device stops acting on that Device (its offers and
    %% streams go); its records are still kept and passed on (PLAN 4d).
    case ba_hex:valid(Peer,64) andalso Peer=/=Self andalso is_pid(ba_session_scope:whereis(ba_session)) of
        true ->
            Old=exclusions(),New=case B of true -> lists:usort([Peer|Old]);false -> lists:delete(Peer,Old) end,
            ok=ba_device_store:save(session_exclusions,New),
            ba_session_device_handler:audio_changed();
        false -> {error,invalid_or_inactive_device}
    end.
contract(Session,Publisher,#{receiver := Receiver,source := Source}) ->
    <<Id:16/binary,_/binary>>=crypto:hash(sha256,term_to_binary({Session,Publisher,Receiver,Source})),binary:encode_hex(Id).
snapshot() ->
    {Public,_}=ba_authentication:identity(),Id=binary:encode_hex(Public),
    #{session := Session,connection := Connection,broadcast := Broadcast}=ba_join:published(),
    Config=ba_device_config:snapshot(),
    Base=#{profile => session_control,device => Id,device_name => ba_device_label:local(Id),device_label => ba_device_label:display(ba_device_label:name()),session => Session,connection => Connection,contacts => ba_saved_sessions:list(),live => #{microphone => ba_settings:get(mic_live,false)=:=true,muted => ba_settings:get(muted,false)=:=true},
        receptions => safe(fun ba_reception:status/0,#{}),
        default_reception => ba_invitation:default_reception(),
        configuration => maps:without([entries],Config),consent => (ba_device_config:consent())#{broadcast => Broadcast},excluded => exclusions(),messages => [],devices => [],
        audio_diagnostics => ba_audio_diagnostics:options(),audio => #{},clock => #{state => idle},
        unavailable_capabilities => unavailable_capabilities()},
    case maps:get(state,Session) of
        Transition when Transition=:=idle;Transition=:=joining;Transition=:=leaving;Transition=:=ending -> Base;
        _ ->
            Handler=ba_session_device_handler:published_status(),
            Audio=ba_audio_receiver:published_snapshot(),
            Clock=ba_clock:status(),
            LocalName=maps:get(<<"device_name">>,maps:get(capabilities,Handler,#{}),ba_device_label:local(Id)),
            Privileges=device_privileges(),Playback=ba_response_time:playback_states(),
            %% Other Devices' names, playback-control offers and audio errors
            %% arrive in their signed gossip notes.
            Facts=maps:get(device_facts,Session,#{}),
            Paths=ba_direct_path:published_status(),Heard=ba_gossip:heard(),Gossip=ba_gossip:connections(),
            Activity=ba_gossip:device_activity(),
            Peers=[P || P <- ba_direct_path:connected(),lists:member(P,maps:get(participants,Session,[]))],
            Live=maps:from_keys(Peers,true),
            Connected=lists:usort(maps:keys(Live)++ba_sessions:connected_peers(maps:get(session,Session,undefined))),
            Banned=lists:sort(ba_gossip:banned()),
            History=maps:from_keys(Connected,true),
            Devices=[#{id => D,name => case D=:=Id of true -> LocalName;false -> maps:get(<<"name">>,maps:get(D,Facts,#{}),<<>>) end,
                local => D=:=Id,excluded => excluded(D),
                gossip => maps:get(D,Gossip,#{state => not_yet_connected}),
                gossip_activity => maps:get(D,Activity,unknown),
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
                || D <- lists:usort(Connected++maps:keys(Paths)++maps:get(members,Session,[])),not lists:member(D,Banned)],
            SessionView=case Session of
                #{state := authorized} -> Session#{activity => session_activity(Peers,Handler,Audio)};
                _ -> Session
            end,
            Base#{device_name := LocalName,session := SessionView,handler => Handler,devices := Devices,audio := Audio,clock := Clock,
                connected_this_run => Connected--Banned,
                %% Banned for this Session (Unban lifts it); not in the Devices list.
                banned => Banned,
                %% Direct gossip paths per neighbour: state and datagrams received.
                direct => Paths,
                messages := safe(fun ba_chat:history/0,[])}
    end.

%% This Device's view of the Session. Remembered contacts and the local
%% Device do not count as neighbours. A broadcast takes priority.
session_activity(Peers,Handler,Audio) ->
    LocalBroadcast=case Handler of
        #{audio := #{broadcast := #{state := running}}} -> true;
        _ -> false
    end,
    RemoteBroadcast=lists:any(fun
        (#{source_key := <<"default-output">>,paused := false}) -> true;
        (_) -> false
    end,maps:get(offers,Audio,[])),
    case {LocalBroadcast orelse RemoteBroadcast,Peers} of
        {true,_} -> on_air;
        {false,[]} -> empty;
        {false,_} -> quiet
    end.

%% A slow part of the snapshot holds up every window (ba_view_stream): logged,
%% so a frozen UI names the process it waited for (2026-11-29, Wi-Fi off on
%% the iPhone froze the UI for 15-20 s).
safe(F,Default) ->
    Start=erlang:monotonic_time(millisecond),
    Result=try F() catch exit:_ -> Default end,
    case erlang:monotonic_time(millisecond)-Start of
        Ms when Ms>=300 ->
            {module,M}=erlang:fun_info(F,module),{name,N}=erlang:fun_info(F,name),
            logger:warning("Snapshot: ~ts:~ts took ~B ms",[M,N,Ms]);
        _ -> ok
    end,
    Result.
%% Capabilities this platform's engine shell cannot provide, with the reason
%% shown to the user (#{<<"microphone">> | <<"broadcast">> => Text}).
unavailable_capabilities() ->
    Audio=ba_audio_capture:unavailable(),
    %% Track control drives Music on a Mac; iPhone shares audio but cannot.
    case {os:type(),ba_settings:env("BA_PLATFORM","")=/="ios",maps:is_key(<<"broadcast">>,Audio)} of
        {{unix,darwin},true,false} -> Audio;
        _ -> Audio#{<<"playback_control">> => <<"Playback control is available when broadcasting Music on macOS.">>}
    end.
device_privileges() ->
    maps:map(fun(_,Wires) -> ba_privileges:names(Wires) end,ba_session:published_privileges()).
