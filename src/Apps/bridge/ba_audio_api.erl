%% BEAM Audio commands for the local Device API. The shared dispatcher
%% enforces the declared vocabulary and attaches snapshots and request IDs.
-module(ba_audio_api).
-behaviour(device_api).
-export([components/0,silent_components/0]).
-export([commands/0,command/2,readiness/1,readiness/2]).

%% A hosted Device with audio: everything the application configures for its own
%% Device. Its audio goes through the VM's one engine.
components() ->
    _=application:load(ba_device),
    maps:from_list(application:get_all_env(ba_device)).

%% Reuse the app's inspection policy and graph format. Reports query
%% the payload provider for an existing engine without starting one.
silent_components() ->
    Providers=maps:from_list([{K,swarm_settings:component(K)} ||
                              K <- [session_reports,private_reads,stream_payload,resource_policy,session_policy]]),
    %% Keep Session settings and alarms without starting the playback workers.
    #{gossip_lanes := Lanes}=swarm_devices:components(),
    Shared=[case Lane of
        {swarm_session_lane,Worker,Owners} -> {swarm_session_lane,Worker,[maps:get(session_policy,Providers)|Owners]};
        _ -> Lane
    end || Lane <- Lanes],
    Providers#{gossip_lanes => Shared,command_api => device_api}.

%% What the user allows, and everything that has a policy (always, ask or no).
-define(CAPABILITIES,[speaker,microphone,broadcast,inspect,calibrate_speaker,calibrate_microphone]).
-spec commands() -> [device_api:command()].
commands() -> [
    {connection_graph,window,read,<<"This Device's own neighbour links and streams.">>,[]},
    {session_connection_graph,window,read,<<"Neighbour links and audio streams from available reports.">>,
        [{<<"t_max_ms">>,<<"integer">>,optional,<<"Longest wait, up to 120000.">>},
         {<<"max_devices">>,<<"integer">>,optional,<<"Stop once this many Devices answered.">>}]},
    {session_connection_graph_so_far,window,read,<<"What the last Session graph collection has received so far.">>,[]},
    {session_graph_watch,window,read,<<"Read the watched Session graph and renew the watch.">>,
        [{<<"interval_ms">>,<<"integer">>,required,<<"How often Devices report.">>},
         {<<"lease_ms">>,<<"integer">>,required,<<"How long the watch lasts, up to 120000.">>}]},
    {audio_diagnostics,window,read,<<"Audio diagnostic options and readings.">>,
        [{<<"options">>,<<"object">>,optional,<<"Which diagnostics to read.">>},
         {<<"device">>,<<"string">>,optional,<<"Another Device's ID, for the Monitor.">>}]},
    {calibration_results,window,read,<<"The last calibration rounds this Device has, with arrivals, offsets and failures. map is the earlier round that still gives the positions, or null when the latest does.">>,[]},
    {session_clocks,window,read,<<"How well every Device knows UTC, the clock all play by: source, uncertainty, last change and age of its latest reading.">>,
        [{<<"device">>,<<"string">>,optional,<<"Only this Device: its ID or the unique start of it.">>}]},
    {session_report,window,read,<<"What happened lately on every Device, or one: playback faults with times, levels, volume, delays, joining, stream changes, queues, processors and network. Start here to find a cause. null is unknown. Each Device's Inspect policy applies. Can take a minute.">>,
        [{<<"minutes">>,<<"integer">>,optional,<<"How far back, 1 to 120. Default 15.">>},
         {<<"to_ms">>,<<"integer">>,optional,<<"UTC millisecond where the time ends. Default now.">>},
         {<<"device">>,<<"string">>,optional,<<"Only this Device: its ID or the unique start of it.">>}]},
    {audio_endpoints,window,read,<<"Every speaker and microphone in the Session, one row per channel: volume, level, measured level and offset, applied offset, and the delay the OS reports. null is unknown. Each Device's Inspect setting decides whether it answers.">>,
        [{<<"device">>,<<"string">>,optional,<<"Only this Device: its ID or the unique start of it.">>}]},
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
    {bridge,window,action,<<"As a Bridge, pass Broadcasts on between all Sessions this Device is in.">>,
        [{<<"enabled">>,<<"boolean">>,required,<<"On or off (the default).">>}]},
    {reach,window,action,<<"How many Bridges this Device's Broadcast may cross.">>,
        [{<<"crossings">>,<<"integer">>,required,<<"0 (the default: only the Sessions this Device is in) to 8.">>}]},
    {speakers,window,read,<<"The outputs this Device can play on, the one in use first, and the chosen one (empty: the system's default).">>,[]},
    {choose_speaker,window,action,<<"Play on this output, also after a restart.">>,
        [{<<"output">>,<<"string">>,required,<<"An id from speakers; empty follows the system's default; ios opens the iPhone's own list.">>}]},
    {sounds,window,read,<<"The test sounds about to play or playing: device (start of its ID), channel, in_ms, ms, pitch f1 to f2 in Hz, level; raw ones skip the delay correction.">>,[]},
    {moving_sound,window,action,<<"Play notes moving along a path through the room, on this Device and its neighbours.">>,
        [{<<"speakers">>,<<"array">>,required,<<"Where the speakers are: device, channel, position [x,y,z] in metres (Y up) and, optionally, late_ms.">>},
         {<<"path">>,<<"array">>,required,<<"2 to 32 positions [x,y,z] in metres, evenly spaced over the time.">>},
         {<<"notes">>,<<"array">>,required,<<"1 to 64 [at ms, Hz]; 0 Hz is a puff of hiss.">>},
         {<<"ms">>,<<"integer">>,required,<<"How long, 1000 to 30000.">>},
         {<<"after_ms">>,<<"integer">>,optional,<<"Start this much later, to follow another sound.">>}]},
    {output_delay,window,action,<<"Set by hand how long the output playing now is delayed in this Session.">>,
        [{<<"ms">>,<<"number">>,required,<<"Milliseconds, 0 to 10000.">>}]},
    {offset,window,action,<<"Set the Session's Response time (needs the right to change it).">>,
        [{<<"offset_ms">>,<<"integer">>,required,<<"Response time in ms (0 to 10000), or a string: automatic, or automatic-4 (fastest) to automatic+4 (safest).">>},
         {<<"ack_only">>,<<"boolean">>,optional,<<"Reply without the snapshot; the published policy confirms it.">>}]},
    {playback_step,window,action,<<"Ask an on-air Device to go to the previous or next track, or pause.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},
         {<<"direction">>,<<"string">>,required,<<"previous, next or playpause.">>},
         {<<"incarnation">>,<<"string">>,required,<<"The broadcast's incarnation from the snapshot.">>}]},
    %% ---- This Device's settings
    {capability,window,action,<<"Allow or refuse one of this Device's capabilities.">>,
        [{<<"capability">>,<<"string">>,required,one_of(?CAPABILITIES)},
         {<<"enabled">>,<<"boolean">>,required,<<"Allowed or not.">>}]},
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
    {readiness,owner,read,<<"Whether this Device is admitted, synchronized and running its audio, and whether audio flows since previous.">>,
        [{<<"previous">>,<<"object">>,optional,<<"The progress counters of an earlier readiness.">>}]},
    {capabilities,owner,action,<<"Allow or refuse several capabilities at once.">>,
        [{<<"consent">>,<<"object">>,required,<<"Capability name to true or false.">>}]}
  ].

command(connection_graph,_) -> ba_connection_map:local();
command(session_connection_graph,#{<<"t_max_ms">> := Ms,<<"max_devices">> := Max})
        when is_integer(Ms),Ms>0,Ms=<120000,is_integer(Max),Max>0 -> ba_connection_map:session({wait,Ms,Max});
command(session_connection_graph,#{<<"t_max_ms">> := Ms}) when is_integer(Ms),Ms>0,Ms=<120000 ->
    ba_connection_map:session({wait,Ms});
command(session_connection_graph,#{<<"max_devices">> := Max}) when is_integer(Max),Max>0 ->
    ba_connection_map:session({limit,Max});
command(session_connection_graph,_) -> ba_connection_map:session();
command(session_connection_graph_so_far,_) -> ba_connection_map:partial();
%% Each call is both a read of what has arrived and a renewal of the watch for lease_ms more.
command(session_graph_watch,#{<<"interval_ms">> := Interval,<<"lease_ms">> := Lease})
        when is_integer(Interval),Interval>0,is_integer(Lease),Lease>0,Lease=<120000 ->
    case ba_connection_map:watched(Interval,Lease) of
        {ok,#{devices := Devices}=Graph} -> {ok,Graph#{names := named(Devices)}};
        Error -> Error
    end;
command(audio_diagnostics,#{<<"options">> := Options}=R) ->
    case maps:find(<<"device">>,R) of
        {ok,Device} -> swarm_monitor:configure(Device,Options);
        error -> ba_audio_diagnostics:configure(Options)
    end;
command(audio_diagnostics,_) -> {ok,ba_audio_diagnostics:options()};
command(session_clocks,R) -> swarm_session_report:clocks(R);
command(calibration_results,_) -> ba_calibration:request(results);
command(session_report,R) -> swarm_session_report:collect(R);
command(audio_endpoints,R) -> ba_audio_endpoints:session(R);

%% Audio controls reply to the submission; the published state confirms it.
command(audio_control,Request) ->
    Id=maps:get(<<"request_id">>,Request,null),
    Reply=try submit_audio_control(Request,Id) of
        {ok,Data} -> #{<<"error">> => null,<<"result">> => Data};
        {error,Reason} -> #{<<"error">> => swarm_device_api:printable(Reason)}
    catch exit:_ -> #{<<"error">> => <<"Audio controls are unavailable.">>} end,
    {ack,Reply#{<<"request_id">> => Id}};
%% The app gets confirmation from the published offset policy. Reply only to
%% the submission, without building and sending another Session snapshot.
command(offset,#{<<"ack_only">> := true,<<"offset_ms">> := Offset}) ->
    Error=try ba_response_time:set(Offset) of
        ok -> null;
        {error,forbidden} -> <<"This Device cannot change the response time.">>;
        {error,Reason} -> swarm_device_api:printable(Reason)
    catch exit:_ -> <<"The response-time request could not be confirmed.">> end,
    {ack,#{<<"error">> => Error}};
%% This Device's audio (audio_control is answered above)
%% Live audio actions next to ON AIR; saved like every Device setting.
%% Pressing either button takes it over: its choice becomes Ask (owner 2026-11-30).
command(silence,#{<<"target">> := Target}) -> ba_session_policy:silence(Target);
command(microphone_live,#{<<"enabled">> := B}) when is_boolean(B) ->
    ok=swarm_device_config:take_control(microphone,B),swarm_settings:put(mic_live,B);
command(sounds,_) -> {ok,ba_sounds:coming()};
command(moving_sound,#{<<"speakers">> := Speakers,<<"path">> := Path,<<"notes">> := Notes,<<"ms">> := Ms}=R)
        when is_list(Speakers),is_list(Path),is_list(Notes),is_integer(Ms) ->
    After=maps:get(<<"after_ms">>,R,0),
    case {swarm_session:published_status(),ba_calibration:participants()} of
        {#{state := authorized,id := Self},{ok,Neighbours}} when is_integer(After),After>=0,After=<30000 ->
            ba_cues:moving_sound(Self,Neighbours,Speakers,Path,Notes,Ms,After);
        {_,{error,_}=Error} -> Error;
        _ -> {error,<<"Join a Session first; after_ms is 0 to 30000.">>}
    end;
command(output_delay,#{<<"ms">> := Ms}) when is_number(Ms),Ms>=0,Ms=<10000 -> ba_session_alignment:edit(Ms);
command(output_delay,_) -> {error,<<"Expected a delay from 0 to 10000 ms.">>};
command(speaker_mute,#{<<"muted">> := B}) when is_boolean(B) ->
    ok=swarm_device_config:take_control(speaker,not B),
    ok=swarm_settings:put(muted,B);
command(bridge,#{<<"enabled">> := B}) when is_boolean(B) -> swarm_settings:put(bridge,B);
command(reach,#{<<"crossings">> := N}) when is_integer(N),N>=0,N=<8 -> swarm_settings:put(reach,N);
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
%% This Device's settings
command(capability,#{<<"capability">> := <<"broadcast">>,<<"enabled">> := B}) -> ba_audio_controls:capability(broadcast,B);
command(capability,#{<<"capability">> := K,<<"enabled">> := B}=R) ->
    swarm_device_config:change(#{named(K,?CAPABILITIES) => B},device_consent:config_options(R));
command(audio_lifecycle,#{<<"active">> := Active}) when is_boolean(Active) ->
    swarm_trace:emit(<<"audio_lifecycle_changed">>,#{stage => <<"control">>,value => case Active of true -> 1;false -> 0 end}),
    application:set_env(ba_device,audio_suspended,not Active),
    [ok=gen_server:call(P,case Active of true -> resume;false -> suspend end) || P <- swarm_session_scope:all(ba_stream_host)],
    swarm_published_state:notify(audio_changed);
command(audio_engine_refresh,R) ->
    case maps:get(<<"broadcast_running">>,R,true) of
        false -> ok=ba_audio_controls:capability(broadcast,false);
        true -> ok
    end,
    ba_session_device_handler:refresh();

%% The CLI only
command(monitor,R) ->
    Options=maps:with([<<"die_off_ms">>,<<"t_max_ms">>,<<"levels">>,<<"peer_limit">>,<<"full_graph">>],R),
    {ok,swarm_monitor:snapshot(Options#{metrics => maps:get(<<"metrics">>,R,false)})};
command(readiness,R) ->
    Snapshot=swarm_device_state:application_snapshot(),
    {ok,readiness(Snapshot#{audio := ba_stream_host:diagnostic_snapshot()},maps:get(<<"previous">>,R,#{}))};
command(capabilities,#{<<"consent">> := Values}=R) ->
    Patch=maps:from_list([{named(K,?CAPABILITIES),B} || {K,B} <- maps:to_list(Values)]),
    swarm_device_config:change(Patch,device_consent:config_options(R));
command(_,_) -> {error,<<"Unsupported request.">>}.

%% ---- Helpers

%% Device names for a graph: each report carries its own. Only an older Device, whose
%% report has none, is asked: asking everybody floods a large Session.
named(Devices) ->
    Names=#{Id => Name || Id := #{<<"device_name">> := Name} <- Devices},
    Facts=swarm_device_facts:get(maps:keys(Devices)--maps:keys(Names)),
    maps:merge(Names,#{Id => Name || Id := #{<<"name">> := Name} <- Facts}).

submit_audio_control(#{<<"control">> := Control,<<"enabled">> := Desired},Id)
        when is_boolean(Desired),is_binary(Id),byte_size(Id)>0,byte_size(Id)=<128 ->
    case Control of
        <<"broadcast">> -> ba_audio_controls:submit(broadcast,Desired,Id);
        <<"microphone">> -> ba_audio_controls:submit(microphone,Desired,Id);
        <<"speaker">> -> ba_audio_controls:submit(speaker,Desired,Id);
        _ -> {error,invalid_audio_control}
    end;
submit_audio_control(_,_) -> {error,invalid_audio_control}.

%% The key with this name on the wire; any other name is an invalid request.
named(Name,Keys) -> [Key]=[K || K <- Keys,atom_to_binary(K)=:=Name],Key.
one_of(Keys) ->
    Names=[atom_to_binary(K) || K <- Keys],
    iolist_to_binary([lists:join(<<", ">>,lists:droplast(Names)),<<" or ">>,lists:last(Names),<<".">>]).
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
    Enabled=[K || K <- maps:keys(Progress),maps:get(K,Consent,false)],
    Enabled=/=[] andalso lists:all(fun(K) ->
        (K=/=speaker orelse Receiving) andalso
        maps:get(K,Progress,0)>maps:get(atom_to_binary(K),Previous,maps:get(K,Previous,0))
    end,Enabled);
flowing(_,_) -> false.

readiness(S,Previous) ->
    View=readiness(S),View#{'audio-flowing' => flowing(View,Previous)}.
