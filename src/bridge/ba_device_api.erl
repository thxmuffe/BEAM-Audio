%% Device-local commands shared by app bridges and CLI. Never network RPC.
-module(ba_device_api).
-export([request/1,readiness/1,readiness/2,client_methods/0,methods/0]).
%% Public owner-local commands. The generic CLI uses this list directly;
%% command arguments and their validation belong to the Device API below.
methods() -> lists:usort(client_methods()++[
    <<"monitor">>,<<"session_devices">>,<<"readiness">>,<<"configuration">>,<<"capabilities">>,
    <<"config">>,<<"network_changed">>,<<"audio_lifecycle">>,<<"audio_engine_refresh">>]++ba_maintenance_api:methods()).
%% The one list of commands an app window may send (web, Mac, iOS, Windows).
client_methods() ->
    [<<"measurements">>,<<"audio_diagnostics">>,<<"calibration_results">>,<<"answer_consent">>,<<"playback_step">>,<<"rename_session">>,<<"list_sessions">>,<<"new_session">>,<<"close_session">>,<<"snapshot">>,<<"create_session">>,<<"join_session">>,<<"leave_session">>,
     <<"capability">>,<<"policy">>,<<"auto_accept">>,<<"auto_grant">>,<<"preset">>,<<"decline_privilege">>,<<"forget_saved_session">>,
     <<"ui_get">>,<<"ui_set">>,<<"microphone_live">>,<<"speaker_mute">>,<<"debug">>,<<"undo">>,<<"redo">>,<<"send">>,<<"offset">>,<<"inspect">>,<<"invitation">>,
     <<"request_privilege">>,<<"grant_privilege">>,<<"take_privilege">>,<<"ban_device">>,<<"forget_device">>,<<"exclude">>,
     <<"connection_graph">>,<<"session_connection_graph">>,<<"session_connection_graph_so_far">>,<<"session_graph_watch">>,<<"audio_control">>,
     <<"assistant_spec">>,<<"assistant_tool">>].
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

%% Owner-local measurement and test commands (CLI only) are ba_maintenance_api's.
command(#{<<"method">> := Method}=R) ->
    case lists:member(Method,ba_maintenance_api:methods()) of
        true -> ba_maintenance_api:command(R);
        false -> device_command(R)
    end;
command(R) -> device_command(R).

device_command(#{<<"method">> := <<"measurements">>}=R) -> ba_measurements:request(R,ba_measurement_sources);
device_command(#{<<"method">> := <<"audio_diagnostics">>,<<"options">> := Options}=R) ->
    case maps:find(<<"device">>,R) of
        {ok,Device} -> ba_monitor:configure(Device,Options);
        error -> ba_audio_diagnostics:configure(Options)
    end;
device_command(#{<<"method">> := <<"audio_diagnostics">>}) -> {ok,ba_audio_diagnostics:options()};
device_command(#{<<"method">> := <<"calibration_results">>}) -> {ok,ba_session_calibration:results()};
device_command(#{<<"method">> := <<"inspect">>,<<"device">> := Device}=R) ->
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
device_command(#{<<"method">> := <<"session_devices">>}=R) ->
    ba_quiescence:collect(devices,maps:get(<<"die_off_ms">>,R,2000),maps:get(<<"t_max_ms">>,R,10000));
device_command(#{<<"method">> := <<"connection_graph">>}) -> ba_connection_map:local();
device_command(#{<<"method">> := <<"session_connection_graph">>,<<"t_max_ms">> := Ms,<<"max_devices">> := Max})
        when is_integer(Ms),Ms>0,Ms=<120000,is_integer(Max),Max>0 -> ba_connection_map:session({wait,Ms,Max});
device_command(#{<<"method">> := <<"session_connection_graph">>,<<"t_max_ms">> := Ms})
        when is_integer(Ms),Ms>0,Ms=<120000 -> ba_connection_map:session({wait,Ms});
device_command(#{<<"method">> := <<"session_connection_graph">>}) -> ba_connection_map:session();
device_command(#{<<"method">> := <<"session_connection_graph_so_far">>}) -> ba_connection_map:partial();
%% Each call is both a read of what has arrived and a renewal of the Watch for Lease more ms.
device_command(#{<<"method">> := <<"session_graph_watch">>,<<"interval_ms">> := Interval,<<"lease_ms">> := Lease})
        when is_integer(Interval),Interval>0,is_integer(Lease),Lease>0,Lease=<120000 ->
    case ba_connection_map:watched(Interval,Lease) of
        {ok,#{devices := Devices}=Graph} -> {ok,Graph#{names := named(maps:keys(Devices))}};
        Error -> Error
    end;
device_command(#{<<"method">> := <<"monitor">>}=R) -> {ok,ba_monitor:snapshot((maps:with([<<"die_off_ms">>,<<"t_max_ms">>,<<"levels">>,<<"peer_limit">>,<<"full_graph">>],R))#{metrics => maps:get(<<"metrics">>,R,false)})};
device_command(#{<<"method">> := <<"readiness">>}=R) ->
    Snapshot=ba_device_state:snapshot(),
    {ok,readiness(Snapshot#{audio := ba_stream_host:diagnostic_snapshot()},maps:get(<<"previous">>,R,#{}))};
device_command(#{<<"method">> := <<"audio_engine_refresh">>}=R) ->
    case maps:get(<<"broadcast_running">>,R,true) of
        false -> ok=ba_audio_controls:capability(broadcast,false);
        true -> ok
    end,
    ba_session_device_handler:refresh();
device_command(#{<<"method">> := <<"audio_lifecycle">>,<<"active">> := Active}) when is_boolean(Active) ->
    ba_trace:emit(<<"audio_lifecycle_changed">>,#{stage => <<"control">>,value => case Active of true -> 1;false -> 0 end}),
    application:set_env(ba_device,audio_suspended,not Active),
    case ba_session_scope:whereis(ba_stream_host) of
        undefined -> ok;
        _ when Active -> ba_stream_host:resume();
        _ -> ba_stream_host:suspend()
    end,
    ba_published_state:notify(audio_changed);
%% NWPath also reports cost, fallback and descriptive metadata changes.
%% Those are not evidence that every working ICE/WebSocket path is stale.
device_command(#{<<"method">> := <<"network_changed">>}=R) ->
    Details=maps:get(<<"details">>,R,#{<<"source">> => <<"unspecified">>}),
    Reconnect=ba_network_change:reconnect(Details),
    logger:notice("Network changed: ~ts; reconnect=~p",[json:encode(Details),Reconnect]),
    case Reconnect of
        true ->
            ok=ba_reception_sup:network_changed(),
            ok=ba_direct_path:network_changed(),
            ok=ba_clock:network_changed(),
            [gen_server:cast(P,network_changed) || P <- ba_session_scope:all(ba_stream_host)],ok;
        false -> ok
    end;
device_command(#{<<"method">> := <<"undo">>}=R) -> ba_device_config:undo(config_options(R));
device_command(#{<<"method">> := <<"redo">>}=R) -> ba_device_config:redo(config_options(R));
device_command(#{<<"method">> := <<"configuration">>}) -> {ok,ba_device_config:snapshot()};
device_command(#{<<"method">> := <<"capabilities">>,<<"consent">> := Values}=R) ->
    Patch=maps:from_list([{capability_key(K),B} || {K,B} <- maps:to_list(Values)]),
    ba_device_config:change(Patch,config_options(R));
device_command(#{<<"method">> := <<"capability">>,<<"capability">> := <<"broadcast">>,<<"enabled">> := B}) -> ba_audio_controls:capability(broadcast,B);
device_command(#{<<"method">> := <<"capability">>,<<"capability">> := K,<<"enabled">> := B}=R) ->
    ba_device_config:change(#{capability_key(K) => B},config_options(R));
%% This Device's user answers a pending Ask request for one of its own uses.
device_command(#{<<"method">> := <<"answer_consent">>,<<"key">> := <<"playback_control">>,<<"id">> := Id,<<"allow">> := Allow})
        when is_boolean(Allow) ->
    ba_playback_control:answer(Id,Allow);
device_command(#{<<"method">> := <<"answer_consent">>,<<"key">> := K,<<"allow">> := Allow}=R) when is_boolean(Allow) ->
    ba_device_config:answer(capability_key(K),Allow,config_options(R));
device_command(#{<<"method">> := <<"auto_accept">>,<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_accept(Enabled,config_options(R));
device_command(#{<<"method">> := <<"preset">>,<<"name">> := Name}=R) ->
    case Name of
        <<"no_control">> -> ba_device_config:preset(no_control,config_options(R));
        <<"friendly">> -> ba_device_config:preset(friendly,config_options(R));
        <<"tight">> -> ba_device_config:preset(tight,config_options(R));
        <<"advanced">> -> ba_device_config:preset(advanced,config_options(R));
        _ -> {error,<<"Unknown preset.">>}
    end;
device_command(#{<<"method">> := <<"auto_grant">>,<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_grant(Enabled,config_options(R));
device_command(#{<<"method">> := <<"decline_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:decline(Device,ba_privileges:parse(Name));
device_command(#{<<"method">> := <<"policy">>,<<"key">> := K,<<"value">> := V}=R) ->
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
device_command(#{<<"method">> := <<"exclude">>,<<"device">> := Id,<<"excluded">> := B}) -> ba_exclusions:exclude(Id,B);
device_command(#{<<"method">> := <<"rename_session">>,<<"name">> := Name}) -> ba_session_records:rename(Name);
device_command(#{<<"method">> := <<"request_privilege">>,<<"privilege">> := Name}) ->
    ba_privileges:request(ba_privileges:parse(Name));
device_command(#{<<"method">> := <<"grant_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:give(Device,ba_privileges:parse(Name));
device_command(#{<<"method">> := <<"take_privilege">>,<<"device">> := Device,<<"privilege">> := Name}) ->
    ba_privileges:take(Device,ba_privileges:parse(Name));
device_command(#{<<"method">> := <<"send">>,<<"text">> := Text}) when is_binary(Text) -> ba_chat_command:submit(Text);
device_command(#{<<"method">> := <<"playback_step">>,<<"device">> := Peer,<<"direction">> := Direction,<<"incarnation">> := Inc}) ->
    ba_playback_control:request(Peer,Direction,Inc);
device_command(#{<<"method">> := <<"offset">>,<<"offset_ms">> := Offset}) -> ba_response_time:set(Offset);
device_command(#{<<"method">> := <<"invitation">>}) -> remember_link(ba_session:invite(null));
device_command(#{<<"method">> := <<"snapshot">>}) -> null;
%% A Session exists once its invitation link exists: creating one makes its link.
device_command(#{<<"method">> := <<"create_session">>, <<"name">> := Name, <<"receptions">> := Receptions}=C) ->
    case ba_join:create(Name, Receptions, maps:get(<<"nonce">>, C, undefined)) of
        ok -> _=try remember_link(ba_session:invite(null)) catch _:_ -> ok end,ok;
        Other -> Other
    end;
device_command(#{<<"method">> := <<"join_session">>, <<"invitation">> := Link}=Command) ->
    case ba_join:join(Link,maps:get(<<"reception">>,Command,undefined)) of
        ok -> ba_saved_sessions:link(Link),ok;
        Other -> Other
    end;
%% Live audio actions next to ON AIR; saved like every Device setting.
%% Pressing either button takes it over: its choice becomes Ask (owner 2026-11-30).
device_command(#{<<"method">> := <<"microphone_live">>,<<"enabled">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(microphone,B),ba_settings:put(mic_live,B);
%% Chat's debug switch: whether this Device gossips its audio report and shows debug lines.
device_command(#{<<"method">> := <<"config">>,<<"key">> := K,<<"value">> := V}) -> ba_settings:configure(K,V);
device_command(#{<<"method">> := <<"config">>,<<"key">> := K}) -> ba_settings:lookup(K);
device_command(#{<<"method">> := <<"debug">>,<<"enabled">> := B}) when is_boolean(B) -> ba_settings:put(debug,B);
device_command(#{<<"method">> := <<"debug">>}) -> {ok,ba_settings:get(debug,false)=:=true};
device_command(#{<<"method">> := <<"speaker_mute">>,<<"muted">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(speaker,not B),
    ok=ba_settings:put(muted,B);
%% The window's own state (which page is open) is a Device setting like the rest.
device_command(#{<<"method">> := <<"ui_get">>}) -> {ok,ba_settings:get(ui,#{})};
device_command(#{<<"method">> := <<"ui_set">>,<<"key">> := <<"view">>,<<"value">> := View}) ->
    case lists:member(View,[<<"home">>,<<"chat">>,<<"contacts">>,<<"share">>,<<"settings">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{view => View} end,#{}),ok;
        false -> {error,<<"Unknown page.">>}
    end;
%% The last /ai provider chosen, so a bare /ai listens with it again.
device_command(#{<<"method">> := <<"ui_set">>,<<"key">> := <<"ai_provider">>,<<"value">> := P}) ->
    case lists:member(P,[<<"chatgpt">>,<<"ollama">>,<<"openrouter">>,<<"claude">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{ai_provider => P} end,#{}),ok;
        false -> {error,<<"Unknown AI provider.">>}
    end;
device_command(#{<<"method">> := <<"forget_saved_session">>,<<"entry">> := Session}) ->
    case ba_saved_sessions:forget_session(Session) of
        ok -> ba_sessions:forget(Session);
        Error -> Error
    end;
%% Ban or Unban a Device for the Session.
device_command(#{<<"method">> := <<"ban_device">>,<<"device">> := Device,<<"banned">> := Banned}) ->
    ba_session:ban(Device,Banned);
%% Forget a Device here only; neighbour repair may bring a live one back.
device_command(#{<<"method">> := <<"forget_device">>,<<"device">> := Device}) ->
    ba_session:forget(Device);
%% The private /ai assistant: what it may do, and one of its tool calls.
device_command(#{<<"method">> := <<"assistant_spec">>}) -> {ok,ba_assistant_tools:spec()};
device_command(#{<<"method">> := <<"assistant_tool">>,<<"call">> := Call}=R) when is_map(Call) ->
    case ba_assistant_tools:run(Call#{<<"session">> => maps:get(<<"session">>,R,null)}) of
        {ok,Result} -> {ok,#{<<"ok">> => true,<<"result">> => Result}};
        {error,Reason} -> {ok,#{<<"ok">> => false,<<"error">> => Reason}}
    end;
device_command(#{<<"method">> := <<"leave_session">>}) ->
    ba_join:leave();
device_command(_) ->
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

