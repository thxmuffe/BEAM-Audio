%% Device-local commands shared by app bridges and CLI. Never network RPC.
-module(ba_device_api).
-export([request/1,readiness/1,readiness/2,client_methods/0,methods/0]).
%% Public owner-local commands. The generic CLI uses this list directly;
%% command arguments and their validation belong to the Device API below.
methods() -> lists:usort(client_methods()++[
    <<"monitor">>,<<"session_devices">>,<<"readiness">>,<<"configuration">>,<<"capabilities">>,
    <<"config">>,<<"audio_devices">>,<<"test_clock_shift">>,<<"network_changed">>,<<"audio_lifecycle">>,<<"audio_engine_refresh">>,<<"record_speaker">>,<<"record_speaker_stop">>,<<"audio_streams">>,<<"interrupt_audio">>,<<"calibrate_local">>,<<"synth_tones">>,<<"synth_sweep">>,<<"analyse_tones">>,<<"analyse_sweep">>,<<"analysis_result">>,<<"output_correction">>]).
%% The one list of commands an app window may send (web, Mac, iOS, Windows).
client_methods() ->
    [<<"measurements">>,<<"audio_diagnostics">>,<<"calibration_results">>,<<"answer_consent">>,<<"playback_step">>,<<"rename_session">>,<<"list_sessions">>,<<"new_session">>,<<"close_session">>,<<"snapshot">>,<<"create_session">>,<<"join_session">>,<<"leave_session">>,
     <<"capability">>,<<"policy">>,<<"auto_accept">>,<<"auto_grant">>,<<"preset">>,<<"decline_privilege">>,<<"forget_saved_session">>,
     <<"ui_get">>,<<"ui_set">>,<<"microphone_live">>,<<"speaker_mute">>,<<"debug">>,<<"undo">>,<<"redo">>,<<"send">>,<<"offset">>,<<"inspect">>,<<"invitation">>,
     <<"request_privilege">>,<<"grant_privilege">>,<<"take_privilege">>,<<"ban_device">>,<<"forget_device">>,<<"exclude">>,
     <<"connection_graph">>,<<"session_connection_graph">>,<<"session_connection_graph_so_far">>,<<"session_graph_watch">>,<<"audio_control">>].
request(#{<<"method">> := <<"audio_control">>}=Request) ->
    Id=maps:get(<<"request_id">>,Request,null),
    Reply=try submit_audio_control(Request,Id) of
        {ok,Data} -> #{<<"error">> => null,<<"result">> => Data};
        {error,Reason} -> #{<<"error">> => printable(Reason)}
    catch exit:_ -> #{<<"error">> => <<"Audio controls are unavailable.">>} end,
    Reply#{<<"request_id">> => Id};
%% The app gets confirmation from the published offset policy. Reply only to
%% the submission, without building and sending another Session snapshot.
request(#{<<"method">> := <<"offset">>,<<"ack_only">> := true,<<"offset_ms">> := Offset}=Request) ->
    Error=try ba_response_time:set(Offset) of
        ok -> null;
        {error,forbidden} -> <<"This Device cannot change the response time.">>;
        {error,Reason} -> printable(Reason)
    catch exit:_ -> <<"The response-time request could not be confirmed.">> end,
    (maps:with([<<"request_id">>],Request))#{<<"error">> => Error};
request(Request) when is_map(Request) ->
    %% The owner's local commands are this Device's user deciding; remote
    %% requests are decided by ba_requests instead.
    Reply=try command(Request) of
        {ok,Data} -> (ba_device_state:snapshot())#{<<"error">> => null,<<"result">> => Data};
        ok -> (ba_device_state:snapshot())#{<<"error">> => null};
        null -> (ba_device_state:snapshot())#{<<"error">> => null};
        {error,R} -> (ba_device_state:snapshot())#{<<"error">> => printable(R)}
    catch _:_ -> (ba_device_state:snapshot())#{<<"error">> => <<"Invalid request or unavailable worker.">>} end,
    maps:merge(Reply,maps:with([<<"request_id">>],Request));
request(_) -> request(#{}).

synth_start(#{<<"session_ns">> := N}) when is_integer(N) -> {session_ns,N};
synth_start(_) -> {in_ms,500}.
sweep(R) ->
    F1=maps:get(<<"f1">>,R,20),F2=maps:get(<<"f2">>,R,20000),Ms=maps:get(<<"ms">>,R,4000),
    case lists:all(fun is_integer/1,[F1,F2,Ms]) andalso F1>0 andalso F2>F1 andalso F2=<24000 andalso Ms>0 andalso Ms=<60000 of
        true -> {ok,{sweep,F1,F2,Ms}};
        false -> {error,<<"A sweep needs whole numbers 0 < f1 < f2 =< 24000 Hz and 0 < ms =< 60000.">>}
    end.
analyse(Path,Signal,Start) ->
    case ba_analysis:start(binary_to_list(Path),Signal,Start) of
        {ok,Id} -> {ok,#{id => Id}};
        Error -> Error
    end.

record(Command) ->
    {ok,Engine}=ba_audio_engine:ensure(),
    ba_audio_engine:command(Engine,Command).

interrupt_audio(R,Ssrc,Ms) ->
    Command=#{op => interrupt_audio,ssrc => Ssrc,duration_ms => Ms},
    Selected=case maps:find(<<"provider">>,R) of
        error -> {ok,Command};
        {ok,Provider} ->
            case lists:usort([C || #{role := receiver,peer := P,ssrc := I,conn := C} <-
                    ba_audio_receiver:published_connections(),P=:=Provider,I=:=Ssrc]) of
                [Conn|_] -> {ok,Command#{conn => Conn}};
                [] -> {error,<<"No stream from that provider is connected.">>}
            end
    end,
    Result=case Selected of {ok,C} -> record(C);Error -> Error end,
    case {Result,maps:get(<<"wait">>,R,false)} of
        {{ok,#{start_ns := Start}},true} ->
            %% Wait in this API job, never in the native engine/audio threads.
            timer:sleep(Ms),
            {ok,#{speakers := Rows}}=record(#{op => stream_stats}),
            case [Fault || #{ssrc := I,interruption := #{start_ns := At}=Fault} <- Rows,I=:=Ssrc,At=:=Start] of
                [Fault] -> {ok,Fault};
                _ -> {error,<<"The stream changed during the interruption.">>}
            end;
        _ -> Result
    end.

%% Device names for a graph: this Device's own, and what it already knows of the others.
named(Devices) ->
    {Public,_}=ba_authentication:identity(),Self=binary:encode_hex(Public),
    Own=maps:get(<<"device_name">>,ba_session_device_handler:capabilities(false)),
    Facts=ba_device_facts:get(Devices--[Self]),
    maps:merge(#{Self => Own},maps:map(fun(_,#{<<"name">> := Name}) -> Name end,Facts)).

submit_audio_control(#{<<"control">> := Control,<<"enabled">> := Desired},Id)
        when is_boolean(Desired),is_binary(Id),byte_size(Id)>0,byte_size(Id)=<128 ->
    case Control of
        <<"broadcast">> -> ba_audio_controls:submit(broadcast,Desired,Id);
        <<"microphone">> -> ba_audio_controls:submit(microphone,Desired,Id);
        <<"speaker">> -> ba_audio_controls:submit(speaker,Desired,Id);
        _ -> {error,invalid_audio_control}
    end;
submit_audio_control(_,_) -> {error,invalid_audio_control}.

printable(audio_controls_unavailable) -> <<"Audio controls are unavailable in this Session.">>;
printable(owner_or_valid_invitation_required) -> <<"Rejoin using an invitation to recover the shareable link.">>;
printable(revocation_incomplete) -> <<"Permission is OFF, but stopping has not been confirmed. New grants are blocked; retry OFF or restart the app.">>;
printable(grant_required) -> <<"Only a Device with the grant privilege can change privileges.">>;
printable(ban_privilege_required) -> <<"This Device may not ban Devices.">>;
printable(waiting_for_approval) -> <<"Waiting for this Device's approval in Requests.">>;
printable(declined) -> <<"Declined on this Device. Change the choice in Settings to ask again.">>;
printable(refused) -> <<"Not allowed in this Device's Settings.">>;
printable(grant_holder_unavailable) -> <<"No Device that can grant privileges is reachable right now.">>;
printable(local_approval_required) -> <<"Enable this permission explicitly in My Device; history cannot grant access.">>;
printable(configuration_changed) -> <<"Settings changed in another client. Review the latest state and retry.">>;
printable(invalid_session_config) -> <<"Invalid Session name, Reception address or invitation link.">>;
printable(R) when is_binary(R) -> R;
printable(R) when is_atom(R) -> atom_to_binary(R);
printable(R) -> iolist_to_binary(io_lib:format("~p",[R])).

command(#{<<"method">> := <<"measurements">>}=R) -> ba_measurements:request(R);
command(#{<<"method">> := <<"audio_diagnostics">>,<<"options">> := Options}=R) ->
    case maps:find(<<"device">>,R) of
        {ok,Device} -> ba_monitor:configure(Device,Options);
        error -> ba_audio_diagnostics:configure(Options)
    end;
command(#{<<"method">> := <<"audio_diagnostics">>}) -> {ok,ba_audio_diagnostics:options()};
%% Tests: write this Device's speaker mix to a float WAV (and Path.json when stopped).
%% Owner-local only: not a client method, so apps and web pages cannot send it.
command(#{<<"method">> := <<"record_speaker">>,<<"path">> := Path}) when is_binary(Path) ->
    case filename:pathtype(Path) of
        absolute -> record(#{op => record_start,path => Path});
        _ -> {error,<<"Use an absolute path.">>}
    end;
command(#{<<"method">> := <<"record_speaker_stop">>}) -> record(#{op => record_stop});
%% One local round. Retrieve the channel pairs through analysis_result.
command(#{<<"method">> := <<"calibrate_local">>}) -> ba_local_calibration:start();
command(#{<<"method">> := <<"calibration_results">>}) -> {ok,ba_session_calibration:results()};
%% A random sequence (ms long, default 4 s) from the broadcast's synth, starting
%% at Session time session_ns, or 500 ms from now. Replies the start and the tones.
command(#{<<"method">> := <<"synth_tones">>}=R) ->
    Tones=ba_synth:random_tones(case R of #{<<"ms">> := Total} when is_integer(Total),Total>=100,Total=<60000 -> Total;_ -> 4000 end),
    case ba_audio_capture:synth_play(broadcast,synth_start(R),{tones,Tones}) of
        {ok,At} -> {ok,#{session_ns => At,tones => [#{hz => Hz,ms => Ms} || {Hz,Ms} <- Tones]}};
        Error -> Error
    end;
%% Calibration's output correction (ms, may be fractional): this Device's speaker
%% plays that much later (negative: earlier) than its platform says. Without ms it reads it.
command(#{<<"method">> := <<"output_correction">>,<<"ms">> := Ms}) ->
    case ba_audio_engine:set_output_correction(Ms) of ok -> {ok,#{ms => Ms}};Error -> Error end;
command(#{<<"method">> := <<"output_correction">>}) -> {ok,#{ms => ba_audio_engine:output_correction_ms()}};
%% An exponential sine sweep (f1 to f2 Hz, default 20-20000, over ms, default
%% 4 s) from the broadcast's synth, starting at Session time session_ns, or
%% 500 ms from now. Replies the start and the sweep.
command(#{<<"method">> := <<"synth_sweep">>}=R) ->
    case sweep(R) of
        {ok,{sweep,F1,F2,Ms}=Sweep} ->
            case ba_audio_capture:synth_play(broadcast,synth_start(R),Sweep) of
                {ok,At} -> {ok,#{session_ns => At,f1 => F1,f2 => F2,ms => Ms}};
                Error -> Error
            end;
        Error -> Error
    end;
%% Starts finding the synth's sequence (as synth_tones replied) in a
%% record_speaker recording; replies at once with the analysis id.
command(#{<<"method">> := <<"analyse_tones">>,<<"path">> := Path,<<"tones">> := Tones,<<"session_ns">> := Start})
  when is_binary(Path),is_list(Tones),is_integer(Start) ->
    analyse(Path,{tones,[{Hz,Ms} || #{<<"hz">> := Hz,<<"ms">> := Ms} <- Tones]},Start);
%% The same for a sweep (f1, f2, ms as synth_sweep replied): its impulse response.
command(#{<<"method">> := <<"analyse_sweep">>,<<"path">> := Path,<<"session_ns">> := Start}=R)
  when is_binary(Path),is_integer(Start) ->
    case sweep(R) of {ok,Sweep} -> analyse(Path,Sweep,Start);Error -> Error end;
%% Waits for an analysis to finish (timeout_ms, default 30 s) and replies its result.
command(#{<<"method">> := <<"analysis_result">>,<<"id">> := Id}=R) when is_binary(Id) ->
    ba_analysis:result(Id,maps:get(<<"timeout_ms">>,R,30000));
%% Bounded native measurements through the same owner-local CLI API.
command(#{<<"method">> := <<"audio_streams">>}) ->
    case record(#{op => stream_stats}) of
        {ok,#{speakers := Rows}=Stats} ->
            Connections=ba_audio_receiver:published_connections(),
            Peers=maps:from_list([{Conn,Peer} || #{role := receiver,conn := Conn,peer := Peer} <- Connections]),
            View=ba_audio_receiver:published_snapshot(),
            Paths=maps:get(input_paths,View,[]),
            {ok,Stats#{route_decisions => maps:get(route_decisions,View,#{}),
                        speakers := [R#{source_peer => maps:get(maps:get(source_conn,R,null),Peers,null),
                inputs => [P || #{ssrc := I}=P <- Paths,I=:=maps:get(ssrc,R)]} || R <- Rows]}};
        Error -> Error
    end;
command(#{<<"method">> := <<"audio_devices">>}) -> record(#{op => audio_devices});
%% Owner-local fault injection, timed entirely in native code. Signalling,
%% clocks, other Devices and the backup connections keep running.
%% Test fault injection (owner-local; the engine refuses it unless started with
%% BA_ENGINE_TEST_HOOKS): move the engine's clock map by `ms`, then read UTC again.
command(#{<<"method">> := <<"test_clock_shift">>,<<"ms">> := Ms}) when is_integer(Ms) ->
    case record(#{op => test_clock_shift,ns => Ms*1000000}) of
        {ok,_} -> ba_clock:resync(explicit),ok;
        Error -> Error
    end;
command(#{<<"method">> := <<"interrupt_audio">>,<<"ssrc">> := Ssrc,<<"duration_ms">> := Ms}=R)
        when is_integer(Ssrc),Ssrc>=0,Ssrc=<16#ffffffff,is_integer(Ms),Ms>=1,Ms=<5000 ->
    interrupt_audio(R,Ssrc,Ms);
command(#{<<"method">> := <<"inspect">>,<<"device">> := Device}=R) ->
    {Pub,_}=ba_authentication:identity(),Local=Device=:=binary:encode_hex(Pub),
    case maps:find(<<"log">>,R) of
        {ok,Log} ->
            Query=#{<<"log">> => Log,<<"offset">> => maps:get(<<"offset">>,R,0),<<"length">> => maps:get(<<"length">>,R,ba_inspection:chunk_size())},
            Request=maps:merge(Query,maps:with([<<"version">>],R)),
            ok=ba_inspection:validate_request(Request),
            case Local of true -> ba_inspection:read(Request,<<"local">>);false -> ba_reads:read(Device,Request#{<<"read">> => <<"inspect">>},8000) end;
        error when is_map_key(<<"state">>,R),map_get(<<"state">>,R)=:=true ->
            case Local of true -> ba_inspection:state(<<"local">>);false -> ba_reads:read(Device,#{<<"read">> => <<"state">>},8000) end;
        error -> case Local of
            true -> ba_inspection:capabilities(true,<<"local">>);
            false -> ba_reads:read(Device,#{<<"read">> => <<"capabilities">>,<<"metrics">> => true},8000)
        end
    end;
command(#{<<"method">> := <<"session_devices">>}=R) ->
    ba_quiescence:collect(devices,maps:get(<<"die_off_ms">>,R,2000),maps:get(<<"t_max_ms">>,R,10000));
command(#{<<"method">> := <<"connection_graph">>}) -> ba_connection_map:local();
command(#{<<"method">> := <<"session_connection_graph">>,<<"t_max_ms">> := Ms,<<"max_devices">> := Max})
        when is_integer(Ms),Ms>0,Ms=<120000,is_integer(Max),Max>0 -> ba_connection_map:session({wait,Ms,Max});
command(#{<<"method">> := <<"session_connection_graph">>,<<"t_max_ms">> := Ms})
        when is_integer(Ms),Ms>0,Ms=<120000 -> ba_connection_map:session({wait,Ms});
command(#{<<"method">> := <<"session_connection_graph">>}) -> ba_connection_map:session();
command(#{<<"method">> := <<"session_connection_graph_so_far">>}) -> ba_connection_map:partial();
%% Each call is both a read of what has arrived and a renewal of the Watch for Lease more ms.
command(#{<<"method">> := <<"session_graph_watch">>,<<"interval_ms">> := Interval,<<"lease_ms">> := Lease})
        when is_integer(Interval),Interval>0,is_integer(Lease),Lease>0,Lease=<120000 ->
    case ba_connection_map:watched(Interval,Lease) of
        {ok,#{devices := Devices}=Graph} -> {ok,Graph#{names := named(maps:keys(Devices))}};
        Error -> Error
    end;
command(#{<<"method">> := <<"monitor">>}=R) -> {ok,ba_monitor:snapshot((maps:with([<<"die_off_ms">>,<<"t_max_ms">>,<<"levels">>,<<"peer_limit">>,<<"full_graph">>],R))#{metrics => maps:get(<<"metrics">>,R,false)})};
command(#{<<"method">> := <<"readiness">>}=R) ->
    Snapshot=ba_device_state:snapshot(),
    {ok,readiness(Snapshot#{audio := ba_audio_receiver:diagnostic_snapshot()},maps:get(<<"previous">>,R,#{}))};
command(#{<<"method">> := <<"audio_engine_refresh">>}=R) ->
    case maps:get(<<"broadcast_running">>,R,true) of
        false -> ok=ba_device_state:capability(broadcast,false);
        true -> ok
    end,
    ba_session_device_handler:refresh();
command(#{<<"method">> := <<"audio_lifecycle">>,<<"active">> := Active}) when is_boolean(Active) ->
    ba_audio_trace:emit(<<"audio_lifecycle_changed">>,#{stage => <<"control">>,value => case Active of true -> 1;false -> 0 end}),
    application:set_env(ba_device,audio_suspended,not Active),
    case ba_session_scope:whereis(ba_audio_receiver) of
        undefined -> ok;
        _ when Active -> ba_audio_receiver:resume();
        _ -> ba_audio_receiver:suspend()
    end,
    case ba_session_scope:whereis(ba_session_device_handler) of undefined -> ok;_ -> ba_session_device_handler:audio_changed() end;
%% NWPath also reports cost, fallback and descriptive metadata changes.
%% Those are not evidence that every working ICE/WebSocket path is stale.
command(#{<<"method">> := <<"network_changed">>}=R) ->
    Details=maps:get(<<"details">>,R,#{<<"source">> => <<"unspecified">>}),
    Reconnect=ba_network_change:reconnect(Details),
    logger:notice("Network changed: ~ts; reconnect=~p",[json:encode(Details),Reconnect]),
    case Reconnect of
        true ->
            ok=ba_reception_sup:network_changed(),
            ok=ba_direct_path:network_changed(),
            ok=ba_clock:network_changed(),
            [gen_server:cast(P,network_changed) || P <- ba_session_scope:all(ba_audio_receiver)],ok;
        false -> ok
    end;
command(#{<<"method">> := <<"undo">>}=R) -> ba_device_config:undo(config_options(R));
command(#{<<"method">> := <<"redo">>}=R) -> ba_device_config:redo(config_options(R));
command(#{<<"method">> := <<"configuration">>}) -> {ok,ba_device_config:snapshot()};
command(#{<<"method">> := <<"capabilities">>,<<"consent">> := Values}=R) ->
    Patch=maps:from_list([{capability_key(K),B} || {K,B} <- maps:to_list(Values)]),
    ba_device_config:change(Patch,config_options(R));
command(#{<<"method">> := <<"capability">>,<<"capability">> := <<"broadcast">>,<<"enabled">> := B}) -> ba_device_state:capability(broadcast,B);
command(#{<<"method">> := <<"capability">>,<<"capability">> := K,<<"enabled">> := B}=R) ->
    ba_device_config:change(#{capability_key(K) => B},config_options(R));
%% This Device's user answers a pending Ask request for one of its own uses.
command(#{<<"method">> := <<"answer_consent">>,<<"key">> := <<"playback_control">>,<<"id">> := Id,<<"allow">> := Allow})
        when is_boolean(Allow) ->
    ba_playback_control:answer(Id,Allow);
command(#{<<"method">> := <<"answer_consent">>,<<"key">> := K,<<"allow">> := Allow}=R) when is_boolean(Allow) ->
    ba_device_config:answer(capability_key(K),Allow,config_options(R));
command(#{<<"method">> := <<"auto_accept">>,<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_accept(Enabled,config_options(R));
command(#{<<"method">> := <<"preset">>,<<"name">> := Name}=R) ->
    case Name of
        <<"no_control">> -> ba_device_config:preset(no_control,config_options(R));
        <<"friendly">> -> ba_device_config:preset(friendly,config_options(R));
        <<"tight">> -> ba_device_config:preset(tight,config_options(R));
        <<"advanced">> -> ba_device_config:preset(advanced,config_options(R));
        _ -> {error,<<"Unknown preset.">>}
    end;
command(#{<<"method">> := <<"auto_grant">>,<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_grant(Enabled,config_options(R));
command(#{<<"method">> := <<"decline_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:decline(Device,ba_privileges:parse(Name));
command(#{<<"method">> := <<"policy">>,<<"key">> := K,<<"value">> := V}=R) ->
    Key=case K of
        <<"on_air_requests">> -> on_air_requests;
        <<"rights_requests">> -> rights_requests;
        <<"location">> -> location;
        <<"playback_control">> -> playback_control;
        <<"calibration">> -> calibration;
        <<"dsp">> -> dsp;
        _ -> capability_key(K)
    end,
    Value=case V of <<"always">> -> always;<<"ask">> -> ask;<<"no">> -> no end,
    Result=ba_device_config:policy(Key,Value,config_options(R)),
    %% Always hands the speaker back to the Session: it plays when someone is on air.
    case {Result,Key,Value} of {ok,speaker,always} -> ok=ba_settings:put(muted,false);_ -> ok end,
    Result;
command(#{<<"method">> := <<"exclude">>,<<"device">> := Id,<<"excluded">> := B}) -> ba_device_state:exclude(Id,B);
command(#{<<"method">> := <<"rename_session">>,<<"name">> := Name}) -> ba_session_records:rename(Name);
command(#{<<"method">> := <<"request_privilege">>,<<"privilege">> := Name}) ->
    ba_privileges:request(ba_privileges:parse(Name));
command(#{<<"method">> := <<"grant_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:give(Device,ba_privileges:parse(Name));
command(#{<<"method">> := <<"take_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:take(Device,ba_privileges:parse(Name));
command(#{<<"method">> := <<"send">>,<<"text">> := Text}) when is_binary(Text) -> ba_chat_command:submit(Text);
command(#{<<"method">> := <<"playback_step">>,<<"device">> := Peer,<<"direction">> := Direction,<<"incarnation">> := Inc}) ->
    ba_playback_control:request(Peer,Direction,Inc);
command(#{<<"method">> := <<"offset">>,<<"offset_ms">> := Offset}) -> ba_response_time:set(Offset);
command(#{<<"method">> := <<"invitation">>}) -> remember_link(ba_session:invite(null));
command(#{<<"method">> := <<"snapshot">>}) -> null;
%% A Session exists once its invitation link exists: creating one makes its link.
command(#{<<"method">> := <<"create_session">>, <<"name">> := Name, <<"receptions">> := Receptions}=C) ->
    case ba_join:create(Name, Receptions, maps:get(<<"nonce">>, C, undefined)) of
        ok -> _=try remember_link(ba_session:invite(null)) catch _:_ -> ok end,ok;
        Other -> Other
    end;
command(#{<<"method">> := <<"join_session">>, <<"invitation">> := Link}=Command) ->
    case ba_join:join(Link,maps:get(<<"reception">>,Command,undefined)) of
        ok -> ba_saved_sessions:link(Link),ok;
        Other -> Other
    end;
%% Live audio actions next to ON AIR; saved like every Device setting.
%% Pressing either button takes it over: its choice becomes Ask (owner 2026-11-30).
command(#{<<"method">> := <<"microphone_live">>,<<"enabled">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(microphone,B),ba_settings:put(mic_live,B);
%% Chat's debug switch: whether this Device gossips its audio report and shows debug lines.
command(#{<<"method">> := <<"config">>,<<"key">> := K,<<"value">> := V}) -> ba_settings:configure(K,V);
command(#{<<"method">> := <<"config">>,<<"key">> := K}) -> ba_settings:lookup(K);
command(#{<<"method">> := <<"debug">>,<<"enabled">> := B}) when is_boolean(B) -> ba_settings:put(debug,B);
command(#{<<"method">> := <<"debug">>}) -> {ok,ba_settings:get(debug,false)=:=true};
command(#{<<"method">> := <<"speaker_mute">>,<<"muted">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(speaker,not B),
    ok=ba_settings:put(muted,B);
%% The window's own state (which page is open) is a Device setting like the rest.
command(#{<<"method">> := <<"ui_get">>}) -> {ok,ba_settings:get(ui,#{})};
command(#{<<"method">> := <<"ui_set">>,<<"key">> := <<"view">>,<<"value">> := View}) ->
    case lists:member(View,[<<"home">>,<<"chat">>,<<"contacts">>,<<"share">>,<<"settings">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{view => View} end,#{}),ok;
        false -> {error,<<"Unknown page.">>}
    end;
%% The last /ai provider chosen, so a bare /ai listens with it again.
command(#{<<"method">> := <<"ui_set">>,<<"key">> := <<"ai_provider">>,<<"value">> := P}) ->
    case lists:member(P,[<<"chatgpt">>,<<"ollama">>,<<"openrouter">>,<<"claude">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{ai_provider => P} end,#{}),ok;
        false -> {error,<<"Unknown AI provider.">>}
    end;
command(#{<<"method">> := <<"forget_saved_session">>,<<"entry">> := Session}) ->
    case ba_saved_sessions:forget_session(Session) of
        ok -> ba_sessions:forget(Session);
        Error -> Error
    end;
%% Ban or Unban a Device for the Session.
command(#{<<"method">> := <<"ban_device">>,<<"device">> := Device,<<"banned">> := Banned}) ->
    ba_session:ban(Device,Banned);
%% Forget a Device here only; neighbour repair may bring a live one back.
command(#{<<"method">> := <<"forget_device">>,<<"device">> := Device}) ->
    ba_session:forget(Device);
command(#{<<"method">> := <<"leave_session">>}) ->
    ba_join:leave();
command(_) ->
    {error, <<"Unsupported request.">>}.

remember_link({ok,Link}=Result) when is_binary(Link) -> ba_saved_sessions:link(Link),Result;
remember_link(Result) -> Result.

capability_key(<<"calibrate_microphone">>) -> calibrate_microphone;
capability_key(<<"calibrate_speaker">>) -> calibrate_speaker;
capability_key(<<"inspect">>) -> inspect;
capability_key(<<"speaker">>) -> speaker;
capability_key(<<"microphone">>) -> microphone;
capability_key(<<"broadcast">>) -> broadcast.
config_options(R) -> maps:from_list([{K,V} || {Wire,K} <- [{<<"request_id">>,request_id},{<<"expected_revision">>,expected_revision}],
    {ok,V} <- [maps:find(Wire,R)]]).


%% Predicates are shared policy, not delays chosen by individual UIs/scripts.
readiness(S) ->
    Session=maps:get(session,S),Consent=maps:get(consent,S),
    Rows=maps:get(audio,maps:get(handler,S,#{}),#{}),
    Failures=[#{capability => K,error => maps:get(error,R,<<"Audio failed.">>)} || {K,R} <- maps:to_list(Rows),maps:get(state,R,waiting)=:=error],
    Captures=lists:all(fun(K) -> not maps:get(K,Consent) orelse maps:get(state,maps:get(K,Rows,#{}),waiting)=:=running end,[microphone,broadcast]),
    Authorized=maps:get(state,Session,idle)=:=authorized,
    Clock=maps:get(state,maps:get(clock,S,#{}),idle),
    ClockReady=Clock=:=synchronized andalso maps:get(ready,maps:get(offset_policy,maps:get(clock,S,#{}),#{}),false),
    Subs=maps:get(subscriptions,maps:get(audio,S,#{}),#{}),
    Receiving=lists:any(fun(I) -> maps:get(state,I,waiting)=:=active andalso maps:get(playing,I,false) andalso maps:get(mix_ready,I,false) end,maps:values(Subs)),
    Progress=#{microphone => maps:get(blocks,maps:get(microphone,Rows,#{}),0),
        broadcast => maps:get(blocks,maps:get(broadcast,Rows,#{}),0),
        %% Packets the native speaker received, over its playing subscriptions.
        speaker => lists:sum([N || I <- maps:values(Subs),
            N <- [maps:get(packets,maps:get(stats,maps:get(transport,I,#{}),#{}),0)],is_integer(N)])},
    #{endpoint => true,admitted => Authorized,clock => ClockReady,consent => Consent,
      membership_state => maps:get(state,Session,idle),
      clock_status => maps:with([state,source,last_error,offset_policy,uncertainty_ns],maps:get(clock,S,#{})),
      capabilities => Rows,receptions => maps:get(receptions,S,#{}),
      receiving => Receiving,progress => Progress,
      ready => Authorized andalso ClockReady andalso Captures andalso Failures=:=[],
      failures => Failures}.

flowing(#{ready := true,consent := Consent,progress := Progress,receiving := Receiving},Previous) ->
    Enabled=[K || {K,true} <- maps:to_list(Consent)],
    Enabled=/=[] andalso lists:all(fun(K) ->
        (K=/=speaker orelse Receiving) andalso
        maps:get(K,Progress,0)>maps:get(atom_to_binary(K),Previous,maps:get(K,Previous,0))
    end,Enabled);
flowing(_,_) -> false.

readiness(S,Previous) ->
    View=readiness(S),View#{'audio-flowing' => flowing(View,Previous)}.

