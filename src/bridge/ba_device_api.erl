%% The Device API: every command this Device's own user can give it, from an
%% app window, the app's native host or the CLI. Never network RPC: requests
%% to other Devices go through ba_requests and ba_reads.
%%
%% commands/0 lists each command once. What the table says is used for:
%%   - who may send it: the app bridge and the web bridge send window (and
%%     host) commands, the CLI any (methods/1);
%%   - read or action, what it does and its parameters: the /ai assistant's
%%     tools (ba_assistant_tools), and whoever reads this file.
%% The handlers follow, in the table's order: command/2.
-module(ba_device_api).
-export([request/1,commands/0,methods/1,cancellable_collection/1,readiness/1,readiness/2]).

-type caller() :: window | host | owner.
-type kind() :: read | action.
-type param() :: {binary(),binary(),required | optional,binary()}.
-type command() :: {atom(),caller(),kind(),binary(),[param()]}.
-export_type([caller/0,command/0]).

%% Only observation work follows the local reader's connection lifetime.
%% A submitted mutation must survive its caller closing a terminal.
cancellable_collection(#{<<"method">> := Method}) ->
    lists:member(Method,[<<"inspect">>,<<"monitor">>,<<"session_report">>,
                        <<"session_devices">>,<<"session_connection_graph">>]);
cancellable_collection(_) -> false.


%% Every command also takes request_id, which the reply echoes, and session,
%% which Session tab it is for (ba_sessions). Settings changes take
%% expected_revision, refused if the settings changed meanwhile.
-spec commands() -> [command()].
commands() -> [
    %% ---- The Session as this Device sees it
    {snapshot,window,read,<<"This Device's whole state: Session, members, privileges, audio, settings, requests.">>,[]},
    {list_sessions,window,read,<<"The Session tabs open on this Device (answered by ba_sessions).">>,[]},
    {connection_graph,window,read,<<"This Device's own neighbour links and streams.">>,[]},
    {session_connection_graph,window,read,<<"Neighbour links and audio streams of the whole Session.">>,
        [{<<"t_max_ms">>,<<"integer">>,optional,<<"Longest wait, up to 120000.">>},
         {<<"max_devices">>,<<"integer">>,optional,<<"Stop once this many Devices answered.">>}]},
    {session_connection_graph_so_far,window,read,<<"What the last Session graph collection has received so far.">>,[]},
    {session_graph_watch,window,read,<<"Read the watched Session graph and renew the watch.">>,
        [{<<"interval_ms">>,<<"integer">>,required,<<"How often Devices report.">>},
         {<<"lease_ms">>,<<"integer">>,required,<<"How long the watch lasts, up to 120000.">>}]},
    {measurements,window,action,<<"Live measurements. Status is read-only. Start and stop require the owner. Inspect approval applies.">>,
        [{<<"action">>,<<"string">>,optional,<<"status (default), start or stop.">>},
         {<<"interval_ms">>,<<"integer">>,optional,<<"Sampling interval for start.">>}]},
    {audio_diagnostics,window,read,<<"Audio diagnostic options and readings.">>,
        [{<<"options">>,<<"object">>,optional,<<"Which diagnostics to read.">>},
         {<<"device">>,<<"string">>,optional,<<"Another Device's ID, for the Monitor.">>}]},
    {set_spatial,window,action,<<"Set this Device's placement in the current calibration round.">>,
        [{<<"round">>,<<"string">>,required,<<"Round ID from calibration_results.">>},
         {<<"role">>,<<"string">>,optional,<<"Speaker role, or empty to clear.">>},
         {<<"position">>,<<"array">>,optional,<<"XYZ metres, Y up. [] restores automatic placement.">>}]},
    {calibration_results,window,read,<<"The last calibration rounds this Device has, with arrivals, offsets and failures. map is the earlier round that still gives the positions, or null when the latest does.">>,[]},
    {session_report,window,read,<<"What happened lately on every Device, or one: playback faults with times, levels, volume, delays, joining, stream changes, queues, processors and network. Start here to find a cause. null is unknown. Each Device's Inspect policy applies. Can take a minute.">>,
        [{<<"minutes">>,<<"integer">>,optional,<<"How far back, 1 to 120. Default 15.">>},
         {<<"to_ms">>,<<"integer">>,optional,<<"UTC millisecond where the time ends. Default now.">>},
         {<<"device">>,<<"string">>,optional,<<"Only this Device: its ID or the unique start of it.">>}]},
    {inspect,window,read,<<"Read another Device's capabilities, state or log, under that Device's Inspect policy.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID (64 hex).">>},
         {<<"state">>,<<"boolean">>,optional,<<"true reads its state.">>},
         {<<"streams_before">>,<<"integer">>,optional,<<"Stream decisions before this sequence number.">>},
         {<<"joins_before">>,<<"integer">>,optional,<<"Join events before this sequence number, newest first.">>},
         {<<"after_seq">>,<<"integer">>,optional,<<"For joins, return only events after this cursor; pair with history_id.">>},
         {<<"history_id">>,<<"string">>,optional,<<"Join history generation for after_seq. A mismatch returns retained history.">>},
         {<<"from_ms">>,<<"integer">>,optional,<<"Read level history from UTC milliseconds, inclusive.">>},
         {<<"to_ms">>,<<"integer">>,optional,<<"Last UTC millisecond of the level history range.">>},
         {<<"log">>,<<"string">>,optional,<<"runtime.log or runtime.log.0 through .2. Assistant reads return error summaries. Omit offset for the tail, then use previous_offset for earlier chunks.">>},
         {<<"offset">>,<<"integer">>,optional,<<"Where in the log to start.">>},
         {<<"length">>,<<"integer">>,optional,<<"How much of the log to read.">>},
         {<<"version">>,<<"string">>,optional,<<"The log version from an earlier read.">>}]},
    {ui_get,window,read,<<"Which page this Device's window shows, and the last /ai provider.">>,[]},
    %% ---- This Device's audio
    {audio_control,window,action,<<"Turn this Device's broadcast (on air), microphone or speaker on or off.">>,
        [{<<"control">>,<<"string">>,required,<<"broadcast, microphone or speaker.">>},
         {<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {silence,window,action,<<"Stop Session audio once (requires on_air).">>,
        [{<<"target">>,<<"string">>,required,<<"all, microphones or broadcasts">>}]},
    {microphone_live,window,action,<<"Open or close the microphone right now.">>,
        [{<<"enabled">>,<<"boolean">>,required,<<"Open or closed.">>}]},
    {speaker_mute,window,action,<<"Mute or unmute this Device's speaker.">>,
        [{<<"muted">>,<<"boolean">>,required,<<"Muted or not.">>}]},
    {speakers,window,read,<<"The outputs this Device can play on, the one in use first, and the chosen one (empty: the system's default).">>,[]},
    {choose_speaker,window,action,<<"Play on this output, also after a restart.">>,
        [{<<"output">>,<<"string">>,required,<<"An id from speakers; empty follows the system's default; ios opens the iPhone's own list.">>}]},
    {offset,window,action,<<"Set the Session's Response time (needs the right to change it).">>,
        [{<<"offset_ms">>,<<"integer">>,required,<<"Response time in ms (0 to 10000), or a string: automatic, or automatic-4 (fastest) to automatic+4 (safest).">>},
         {<<"ack_only">>,<<"boolean">>,optional,<<"Reply without the snapshot; the published policy confirms it.">>}]},
    {playback_step,window,action,<<"Ask an on-air Device to go to the previous or next track, or pause.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},
         {<<"direction">>,<<"string">>,required,<<"previous, next or playpause.">>},
         {<<"incarnation">>,<<"string">>,required,<<"The broadcast's incarnation from the snapshot.">>}]},
    %% ---- Chat
    {send,window,action,<<"Post a message to the Session's Chat, seen by everyone and their assistants. /calibrate starts a calibration round with the neighbours. /friendly, /volume 85%, /speaker external (or system; the on-air right is enough) and /config auto-approve: calibration, speaker ask every Device to change that setting (needs the right to give rights).">>,
        [{<<"text">>,<<"string">>,required,<<"The message, up to 12800 bytes; a long one goes in parts.">>},
         {<<"level">>,<<"string">>,optional,<<"debug: shown only on Devices with debug lines on, never run as a command. Default: a message for everyone.">>}]},
    %% ---- People and rights
    {request_privilege,window,action,<<"Ask for a privilege for this Device.">>,
        [{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {grant_privilege,window,action,<<"Give a Device a privilege.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {take_privilege,window,action,<<"Take a privilege from a Device.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {decline_privilege,window,action,<<"Decline a Device's privilege request.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {ban_device,window,action,<<"Ban a Device from the Session, or unban it.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"banned">>,<<"boolean">>,required,<<"Ban or unban.">>}]},
    {exclude,window,action,<<"Stop or resume talking to a Device from this Device only.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"excluded">>,<<"boolean">>,required,<<"Exclude or not.">>}]},
    {forget_device,window,action,<<"Forget a Device here; a live one may come back.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>}]},
    %% ---- This Device's settings
    {policy,window,action,<<"Set how this Device answers a kind of request.">>,
        [{<<"key">>,<<"string">>,required,<<"speaker, microphone, broadcast, inspect, calibrate_speaker, calibrate_microphone, on_air_requests, rights_requests, location, playback_control, config_requests, calibration or dsp.">>},
         {<<"value">>,<<"string">>,required,<<"always, ask or no.">>}]},
    {capability,window,action,<<"Allow or refuse one of this Device's capabilities.">>,
        [{<<"capability">>,<<"string">>,required,<<"speaker, microphone, broadcast, inspect, calibrate_speaker or calibrate_microphone.">>},
         {<<"enabled">>,<<"boolean">>,required,<<"Allowed or not.">>}]},
    {answer_consent,window,action,<<"Answer a pending request in this Device's Requests.">>,
        [{<<"key">>,<<"string">>,required,<<"What it asks for (a capability, playback_control or config_requests).">>},
         {<<"allow">>,<<"boolean">>,required,<<"Allow or decline.">>},
         {<<"id">>,<<"string">>,optional,<<"The request's id, for playback_control and config_requests.">>}]},
    {auto_accept,window,action,<<"Accept requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {auto_grant,window,action,<<"Grant privilege requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {preset,window,action,<<"Apply a settings preset.">>,
        [{<<"name">>,<<"string">>,required,<<"friendly, strict, advanced, or kept: the settings remembered by keep.">>},
         {<<"keep">>,<<"boolean">>,optional,<<"Remember the present settings, for a later kept.">>}]},
    {undo,window,action,<<"Undo the last settings change.">>,[]},
    {redo,window,action,<<"Redo the last undone settings change.">>,[]},
    {debug,window,action,<<"Show or hide debug lines in Chat; without enabled, read it.">>,[{<<"enabled">>,<<"boolean">>,optional,<<"On or off.">>}]},
    {ui_set,window,action,<<"Change the page this Device's window shows, or remember the /ai provider.">>,
        [{<<"key">>,<<"string">>,required,<<"view or ai_provider.">>},
         {<<"value">>,<<"string">>,required,<<"view: home, chat, contacts, share or settings; ai_provider: chatgpt, ollama, openrouter or claude.">>}]},
    %% ---- Sessions
    {rename_session,window,action,<<"Rename the Session (needs the right to).">>,[{<<"name">>,<<"string">>,required,<<"New name.">>}]},
    {invitation,window,read,<<"The Session's invitation link: anyone who has it can join.">>,[]},
    {join_session,window,action,<<"Join a Session with an invitation link.">>,
        [{<<"invitation">>,<<"string">>,required,<<"The link.">>},
         {<<"reception">>,<<"string">>,optional,<<"A Reception address to use instead of the link's.">>}]},
    {leave_session,window,action,<<"Leave the current Session.">>,[]},
    {create_session,window,action,<<"Create a new Session here.">>,
        [{<<"name">>,<<"string">>,required,<<"Its name.">>},{<<"receptions">>,<<"array">>,required,<<"Reception addresses; [] for none.">>},
         {<<"nonce">>,<<"string">>,optional,<<"Makes a repeated create the same one.">>}]},
    {new_session,window,action,<<"Open a new, empty Session tab (answered by ba_sessions).">>,[]},
    {close_session,window,action,<<"Close a Session tab, leaving that Session (answered by ba_sessions).">>,
        [{<<"session">>,<<"string">>,required,<<"The tab's id from list_sessions.">>}]},
    {forget_saved_session,window,action,<<"Forget a saved Session.">>,[{<<"entry">>,<<"string">>,required,<<"The saved Session's id.">>}]},
    %% ---- The private /ai assistant
    {manual,window,read,<<"Search the installed source manuals. Returns paths, line numbers, usage, comments and signatures. All words match one line. Page by 16.">>,
        [{<<"query">>,<<"string">>,required,<<"Topic, module, filename or function, e.g. turn_servers or ba_response_policy.">>},
         {<<"project">>,<<"string">>,optional,<<"beam, avoin or all (default).">>},
         {<<"offset">>,<<"integer">>,optional,<<"Skip this many matches.">>}]},
    {assistant_spec,window,read,<<"What the /ai assistant may do: its instructions and tools.">>,[]},
    {assistant_tool,window,action,<<"Run one of the /ai assistant's tool calls (owner: whether the owner started this turn).">>,
        [{<<"call">>,<<"object">>,required,<<"{name, arguments, owner}.">>}]},
    %% ---- The app's native host
    {network_changed,host,action,<<"The network changed; reconnect where a path is stale.">>,
        [{<<"details">>,<<"object">>,optional,<<"What changed, as the platform reports it.">>}]},
    {audio_lifecycle,window,action,<<"Suspend or resume this Device's audio in every Session; it stays a member.">>,
        [{<<"active">>,<<"boolean">>,required,<<"false suspends, true resumes.">>}]},
    {audio_engine_refresh,host,action,<<"The host restarted its audio engine; attach the streams again.">>,
        [{<<"broadcast_running">>,<<"boolean">>,optional,<<"false: the broadcast capture could not restart.">>}]},
    %% ---- The CLI only
    {monitor,owner,read,<<"The Monitor's view: Devices, levels and the graph.">>,
        [{<<"die_off_ms">>,<<"integer">>,optional,<<"How long answers may stop before collection ends.">>},
         {<<"t_max_ms">>,<<"integer">>,optional,<<"Longest wait.">>},
         {<<"levels">>,<<"boolean">>,optional,<<"Include audio levels.">>},
         {<<"peer_limit">>,<<"integer">>,optional,<<"At most this many Devices.">>},
         {<<"full_graph">>,<<"boolean">>,optional,<<"The whole Session graph.">>},
         {<<"metrics">>,<<"boolean">>,optional,<<"Include metrics.">>}]},
    {session_devices,owner,read,<<"Collect which Devices are in the Session.">>,
        [{<<"die_off_ms">>,<<"integer">>,optional,<<"How long answers may stop before collection ends.">>},
         {<<"t_max_ms">>,<<"integer">>,optional,<<"Longest wait.">>}]},
    {readiness,owner,read,<<"Whether this Device is admitted, synchronized and running its audio, and whether audio flows since previous.">>,
        [{<<"previous">>,<<"object">>,optional,<<"The progress counters of an earlier readiness.">>}]},
    {configuration,owner,read,<<"This Device's settings, with their revision.">>,[]},
    {capabilities,owner,action,<<"Allow or refuse several capabilities at once.">>,
        [{<<"consent">>,<<"object">>,required,<<"Capability name to true or false.">>}]},
    {config,owner,action,<<"Read one runtime setting, or set it with value.">>,
        [{<<"key">>,<<"string">>,required,<<"The setting.">>},{<<"value">>,<<"any">>,optional,<<"Its new value.">>}]}
  ] ++ ba_maintenance_api:commands().

%% The commands a caller may send, as their wire names: the app window its
%% own; the native host those and its own; the CLI every one.
-spec methods(caller()) -> [binary()].
methods(Caller) -> [atom_to_binary(Name) || {Name,For,_,_,_} <- commands(),open(For,Caller)].
open(window,_) -> true;
open(host,Caller) -> Caller=/=window;
open(owner,Caller) -> Caller=:=owner.

%% ---- Requests: a method name in, a reply with the whole snapshot out

request(Request) when is_map(Request) -> answer(name(maps:get(<<"method">>,Request,null)),Request);
request(_) -> request(#{}).

%% The wire name of a command in the table, as its atom; anything else is undefined.
name(Method) when is_binary(Method) ->
    case [Name || {Name,_,_,_,_} <- commands(),atom_to_binary(Name)=:=Method] of
        [Name] -> Name;
        [] -> undefined
    end;
name(_) -> undefined.

%% Audio controls reply to the submission; the published state confirms it.
answer(audio_control,Request) ->
    Id=maps:get(<<"request_id">>,Request,null),
    Reply=try submit_audio_control(Request,Id) of
        {ok,Data} -> #{<<"error">> => null,<<"result">> => Data};
        {error,Reason} -> #{<<"error">> => printable(Reason)}
    catch exit:_ -> #{<<"error">> => <<"Audio controls are unavailable.">>} end,
    Reply#{<<"request_id">> => Id};
%% The app gets confirmation from the published offset policy. Reply only to
%% the submission, without building and sending another Session snapshot.
answer(offset,#{<<"ack_only">> := true,<<"offset_ms">> := Offset}=Request) ->
    Error=try ba_response_time:set(Offset) of
        ok -> null;
        {error,forbidden} -> <<"This Device cannot change the response time.">>;
        {error,Reason} -> printable(Reason)
    catch exit:_ -> <<"The response-time request could not be confirmed.">> end,
    (maps:with([<<"request_id">>],Request))#{<<"error">> => Error};
%% The owner's local commands are this Device's user deciding; remote
%% requests are decided by ba_requests instead.
answer(Method,Request) ->
    Reply=try run(Method,Request) of
        {ok,Data} -> (ba_device_state:snapshot())#{<<"error">> => null,<<"result">> => Data};
        ok -> (ba_device_state:snapshot())#{<<"error">> => null};
        null -> (ba_device_state:snapshot())#{<<"error">> => null};
        {error,R} -> (ba_device_state:snapshot())#{<<"error">> => printable(R)}
    catch _:_ -> (ba_device_state:snapshot())#{<<"error">> => <<"Invalid request or unavailable worker.">>} end,
    maps:merge(Reply,maps:with([<<"request_id">>],Request)).

%% Measurement and test commands are ba_maintenance_api's.
run(Method,Request) ->
    case lists:keymember(Method,1,ba_maintenance_api:commands()) of
        true -> ba_maintenance_api:command(Method,Request);
        false -> command(Method,Request)
    end.

%% ---- The handlers, in the table's order

%% The Session as this Device sees it
command(snapshot,_) -> null;
command(connection_graph,_) -> ba_connection_map:local();
command(session_connection_graph,#{<<"t_max_ms">> := Ms,<<"max_devices">> := Max})
        when is_integer(Ms),Ms>0,Ms=<120000,is_integer(Max),Max>0 -> ba_connection_map:session({wait,Ms,Max});
command(session_connection_graph,#{<<"t_max_ms">> := Ms}) when is_integer(Ms),Ms>0,Ms=<120000 ->
    ba_connection_map:session({wait,Ms});
command(session_connection_graph,_) -> ba_connection_map:session();
command(session_connection_graph_so_far,_) -> ba_connection_map:partial();
%% Each call is both a read of what has arrived and a renewal of the watch for lease_ms more.
command(session_graph_watch,#{<<"interval_ms">> := Interval,<<"lease_ms">> := Lease})
        when is_integer(Interval),Interval>0,is_integer(Lease),Lease>0,Lease=<120000 ->
    case ba_connection_map:watched(Interval,Lease) of
        {ok,#{devices := Devices}=Graph} -> {ok,Graph#{names := named(maps:keys(Devices))}};
        Error -> Error
    end;
command(measurements,R) -> ba_measurements:request(R,ba_measurement_sources);
command(audio_diagnostics,#{<<"options">> := Options}=R) ->
    case maps:find(<<"device">>,R) of
        {ok,Device} -> ba_monitor:configure(Device,Options);
        error -> ba_audio_diagnostics:configure(Options)
    end;
command(audio_diagnostics,_) -> {ok,ba_audio_diagnostics:options()};
command(set_spatial,R) -> ba_calibration_results:place(R);
command(calibration_results,_) -> {ok,ba_session_calibration:results()};
command(session_report,R) -> ba_session_report:collect(R);
command(inspect,#{<<"device">> := Device,<<"streams_before">> := B}) ->
    inspect_history(Device,#{<<"read">> => <<"streams">>,<<"before">> => B});
command(inspect,#{<<"device">> := Device,<<"joins_before">> := B}=R) ->
    inspect_history(Device,maps:merge(#{<<"read">> => <<"joins">>,<<"before">> => B},
                                     maps:with([<<"after_seq">>,<<"history_id">>],R)));
command(inspect,#{<<"device">> := Device,<<"from_ms">> := F,<<"to_ms">> := T}) ->
    inspect_history(Device,#{<<"read">> => <<"levels">>,<<"from_ms">> => F,<<"to_ms">> => T});
command(inspect,R) when is_map_key(<<"from_ms">>,R);is_map_key(<<"to_ms">>,R) -> {error,invalid_request};
command(inspect,#{<<"device">> := Device}=R) ->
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
%% The window's own state (which page is open) is a Device setting like the rest.
command(ui_get,_) -> {ok,ba_settings:get(ui,#{})};

%% This Device's audio (audio_control is answered above)
%% Live audio actions next to ON AIR; saved like every Device setting.
%% Pressing either button takes it over: its choice becomes Ask (owner 2026-11-30).
command(silence,#{<<"target">> := Target}) -> ba_session:silence(Target);
command(microphone_live,#{<<"enabled">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(microphone,B),ba_settings:put(mic_live,B);
command(speaker_mute,#{<<"muted">> := B}) when is_boolean(B) ->
    ok=ba_device_config:take_control(speaker,not B),
    ok=ba_settings:put(muted,B);
command(speakers,_) ->
    {ok,Engine}=ba_audio_engine:ensure(),
    case ba_audio_engine:command(Engine,#{op => audio_devices}) of
        {ok,#{outputs := Outputs}} -> {ok,#{outputs => Outputs,chosen => ba_audio_device:speaker()}};
        Error -> Error
    end;
command(choose_speaker,#{<<"output">> := Id}) when is_binary(Id),byte_size(Id)<1024 -> ba_audio_device:choose_speaker(Id);
command(offset,#{<<"offset_ms">> := Offset}) -> ba_response_time:set(Offset);
command(playback_step,#{<<"device">> := Peer,<<"direction">> := Direction,<<"incarnation">> := Inc}) ->
    ba_playback_control:request(Peer,Direction,Inc);

%% Chat
command(send,#{<<"text">> := Text,<<"level">> := <<"debug">>}) when is_binary(Text) -> ba_chat:send(Text,debug);
command(send,#{<<"text">> := Text}) when is_binary(Text) -> ba_chat_command:submit(Text);

%% People and rights
command(request_privilege,#{<<"privilege">> := Name}) -> ba_privileges:request(ba_privileges:parse(Name));
command(grant_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> ba_privileges:give(Device,ba_privileges:parse(Name));
command(take_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> ba_privileges:take(Device,ba_privileges:parse(Name));
command(decline_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> ba_privileges:decline(Device,ba_privileges:parse(Name));
%% Ban or Unban a Device for the Session.
command(ban_device,#{<<"device">> := Device,<<"banned">> := Banned}) -> ba_session:ban(Device,Banned);
command(exclude,#{<<"device">> := Id,<<"excluded">> := B}) -> ba_exclusions:exclude(Id,B);
%% Forget a Device here only; neighbour repair may bring a live one back.
command(forget_device,#{<<"device">> := Device}) -> ba_session:forget(Device);

%% This Device's settings
command(policy,#{<<"key">> := K,<<"value">> := V}=R) ->
    Key=case K of
        <<"on_air_requests">> -> on_air_requests;
        <<"rights_requests">> -> rights_requests;
        <<"location">> -> location;
        <<"playback_control">> -> playback_control;
        <<"config_requests">> -> config_requests;
        <<"calibration">> -> calibration;
        <<"dsp">> -> dsp;
        _ -> capability_key(K)
    end,
    Value=case V of <<"always">> -> always;<<"ask">> -> ask;<<"no">> -> no end,
    Result=ba_device_config:policy(Key,Value,config_options(R)),
    %% Always hands the speaker back to the Session: it plays when someone is on air.
    case {Result,Key,Value} of {ok,speaker,always} -> ok=ba_settings:put(muted,false);_ -> ok end,
    Result;
command(capability,#{<<"capability">> := <<"broadcast">>,<<"enabled">> := B}) -> ba_audio_controls:capability(broadcast,B);
command(capability,#{<<"capability">> := K,<<"enabled">> := B}=R) ->
    ba_device_config:change(#{capability_key(K) => B},config_options(R));
%% This Device's user answers a pending Ask request for one of its own uses.
command(answer_consent,#{<<"key">> := <<"playback_control">>,<<"id">> := Id,<<"allow">> := Allow}) when is_boolean(Allow) ->
    ba_playback_control:answer(Id,Allow);
command(answer_consent,#{<<"key">> := <<"config_requests">>,<<"id">> := Id,<<"allow">> := Allow}) when is_boolean(Allow) ->
    ba_config_request:answer(Id,Allow);
command(answer_consent,#{<<"key">> := K,<<"allow">> := Allow}=R) when is_boolean(Allow) ->
    ba_device_config:answer(capability_key(K),Allow,config_options(R));
command(auto_accept,#{<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_accept(Enabled,config_options(R));
command(auto_grant,#{<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    ba_device_config:auto_grant(Enabled,config_options(R));
command(preset,#{<<"name">> := Name}=R) ->
    Keep=maps:get(<<"keep">>,R,false)=:=true,
    case Name of
        <<"friendly">> -> ba_device_config:preset(friendly,(config_options(R))#{keep => Keep});
        <<"strict">> -> ba_device_config:preset(strict,(config_options(R))#{keep => Keep});
        <<"advanced">> -> ba_device_config:preset(advanced,config_options(R));
        <<"kept">> -> ba_device_config:preset(kept,config_options(R));
        _ -> {error,<<"Unknown preset.">>}
    end;
command(undo,R) -> ba_device_config:undo(config_options(R));
command(redo,R) -> ba_device_config:redo(config_options(R));
%% Chat's debug switch: whether this Device gossips its audio report and shows debug lines.
command(debug,#{<<"enabled">> := B}) when is_boolean(B) -> ba_settings:put(debug,B);
command(debug,_) -> {ok,ba_settings:get(debug,false)=:=true};
command(ui_set,#{<<"key">> := <<"view">>,<<"value">> := View}) ->
    case lists:member(View,[<<"home">>,<<"chat">>,<<"contacts">>,<<"share">>,<<"settings">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{view => View} end,#{}),ok;
        false -> {error,<<"Unknown page.">>}
    end;
%% The last /ai provider chosen, so a bare /ai listens with it again.
command(ui_set,#{<<"key">> := <<"ai_provider">>,<<"value">> := P}) ->
    case lists:member(P,[<<"chatgpt">>,<<"ollama">>,<<"openrouter">>,<<"claude">>]) of
        true -> _=ba_settings:update(ui,fun(UI) -> UI#{ai_provider => P} end,#{}),ok;
        false -> {error,<<"Unknown AI provider.">>}
    end;

%% Sessions (list_sessions, new_session and close_session are ba_sessions')
command(rename_session,#{<<"name">> := Name}) -> ba_session_operations:rename(Name);
command(invitation,_) -> remember_link(ba_session:invite(null));
command(join_session,#{<<"invitation">> := Link}=R) ->
    case ba_join:join(Link,maps:get(<<"reception">>,R,undefined)) of
        ok -> ba_saved_sessions:link(Link),ok;
        Other -> Other
    end;
command(leave_session,_) -> ba_join:leave();
%% A Session exists once its invitation link exists: creating one makes its link.
command(create_session,#{<<"name">> := Name,<<"receptions">> := Receptions}=R) ->
    case ba_join:create(Name,Receptions,maps:get(<<"nonce">>,R,undefined)) of
        ok ->
            %% The Session said its name before its link was saved.
            _=try {ok,Link}=remember_link(ba_session:invite(null)),{_,I}=ba_invitation:parse_invitation(Link),
                ba_saved_sessions:touch(maps:get(<<"session">>,I),Name) catch _:_ -> ok end,ok;
        Other -> Other
    end;
command(forget_saved_session,#{<<"entry">> := Session}) ->
    case ba_saved_sessions:forget_session(Session) of
        ok -> ba_sessions:forget(Session);
        Error -> Error
    end;

%% The private /ai assistant
command(manual,R) -> ba_manual:search(R);
command(assistant_spec,_) -> {ok,ba_assistant_tools:spec()};
command(assistant_tool,#{<<"call">> := Call}=R) when is_map(Call) ->
    case ba_assistant_tools:run(Call#{<<"session">> => maps:get(<<"session">>,R,null)}) of
        {ok,Result} -> {ok,#{<<"ok">> => true,<<"result">> => Result}};
        {error,Reason} -> {ok,#{<<"ok">> => false,<<"error">> => Reason}}
    end;

%% The app's native host
%% NWPath also reports cost, fallback and descriptive metadata changes.
%% Those are not evidence that every working ICE/WebSocket path is stale.
command(network_changed,R) ->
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
command(audio_lifecycle,#{<<"active">> := Active}) when is_boolean(Active) ->
    ba_trace:emit(<<"audio_lifecycle_changed">>,#{stage => <<"control">>,value => case Active of true -> 1;false -> 0 end}),
    application:set_env(ba_device,audio_suspended,not Active),
    [ok=gen_server:call(P,case Active of true -> resume;false -> suspend end) || P <- ba_session_scope:all(ba_stream_host)],
    ba_published_state:notify(audio_changed);
command(audio_engine_refresh,R) ->
    case maps:get(<<"broadcast_running">>,R,true) of
        false -> ok=ba_audio_controls:capability(broadcast,false);
        true -> ok
    end,
    ba_session_device_handler:refresh();

%% The CLI only
command(monitor,R) ->
    Options=maps:with([<<"die_off_ms">>,<<"t_max_ms">>,<<"levels">>,<<"peer_limit">>,<<"full_graph">>],R),
    {ok,ba_monitor:snapshot(Options#{metrics => maps:get(<<"metrics">>,R,false)})};
command(session_devices,R) ->
    ba_quiescence:collect(devices,maps:get(<<"die_off_ms">>,R,2000),maps:get(<<"t_max_ms">>,R,10000));
command(readiness,R) ->
    Snapshot=ba_device_state:snapshot(),
    {ok,readiness(Snapshot#{audio := ba_stream_host:diagnostic_snapshot()},maps:get(<<"previous">>,R,#{}))};
command(configuration,_) -> {ok,ba_device_config:snapshot()};
command(capabilities,#{<<"consent">> := Values}=R) ->
    Patch=maps:from_list([{capability_key(K),B} || {K,B} <- maps:to_list(Values)]),
    ba_device_config:change(Patch,config_options(R));
command(config,#{<<"key">> := K,<<"value">> := V}) -> ba_settings:configure(K,V);
command(config,#{<<"key">> := K}) -> ba_settings:lookup(K);

command(_,_) -> {error,<<"Unsupported request.">>}.

%% ---- Helpers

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

printable(on_air_required) -> <<"You need the On air privilege for this action.">>;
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

%% ---- Readiness: shared policy, not delays chosen by individual UIs or scripts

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

inspect_history(Device,Read) ->
    ok=ba_inspection:valid_read(Read),
    {Pub,_}=ba_authentication:identity(),
    case Device=:=binary:encode_hex(Pub) of
        true -> ba_inspection:answer_read(Read,<<"local">>);
        false -> ba_reads:read(Device,Read,8000)
    end.
