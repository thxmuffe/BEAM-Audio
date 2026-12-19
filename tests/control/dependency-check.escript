#!/usr/bin/env escript
%%! -noshell
%% The dependency rule of docs/DESIGN.md "Code structure": a module may call
%% modules in its own layer or below, never above. Layers are listed here, lowest
%% first. A call upward is a violation; the known ones are in
%% dependency-baseline.txt, which may only shrink: a new violation fails, and so
%% does a module missing from the table. Fix one, delete its line.
%%
%% Usage: escript tests/control/dependency-check.escript [--list]
-mode(compile).

layers() -> [
    {base,       [ba_cose,ba_hex,ba_json,ba_local_ip,ba_authentication,ba_clock_mapping,ba_native_env,
                  ba_session_scope,ba_settings,ba_published_state,ba_stall,
                  ba_device_store,ba_device_config,ba_device_permission,ba_diagnostics,ba_audio_trace]},
    {time,       [ba_sntp,ba_clock,ba_clock_sup]},
    {engine,     [ba_audio_engine,ba_audio_engine_transport,ba_synth]},
    {transport,  [ba_reception,ba_reception_connection,ba_reception_sup,ba_direct_path,ba_neighbours,
                  ba_ice_diagnostics,ba_network_change]},
    {session,    [ba_gossip,ba_gossip_events,ba_gossip_record,ba_gossip_store,ba_join,ba_observations,ba_trickle,ba_gossip_tree,ba_rating,ba_fold,
                  ba_chat,ba_invitation,ba_session,ba_session_records,ba_session_runtime_sup,ba_session_sup,
                  ba_session_trees_sup,ba_sessions,ba_sessions_sup,ba_registry_watch,ba_privileges,ba_requests,
                  ba_reads,ba_quiescence,ba_watch,ba_response_time,ba_connection_map,ba_saved_sessions,
                  ba_measurements,ba_measurement_sources]},
    {streams,    [ba_analysis,ba_audio,ba_audio_capture,ba_audio_controls,ba_audio_receiver,ba_audio_source,ba_audio_sup,
                  ba_audio_worker,ba_media_session,ba_stream_format,ba_subscription,ba_audio_feed,ba_audio_route,
                  ba_stream_routing,ba_audio_diagnostics,ba_audio_observer]},
    {device,     [ba_session_calibration,ba_local_calibration,ba_device_facts,ba_device_label,ba_device_state,ba_local_graph,ba_playback_control,
                  ba_session_device_handler,ba_session_device_sup,ba_session_device_worker_sup,
                  ba_crash_notices,ba_inspection,ba_monitor]},
    {edge,       [ba_bridge,ba_chat_command,ba_device_api,ba_ios,ba_view_stream,ba_cli,ba_cli_device,ba_cli_graph,ba_cli_monitor,
                  ba_cli_store,ba_cli_measurements,ba_cli_statistics,ba_cli_grammar,ba_device_web_app,ba_device_web_cli,ba_device_web_handler,ba_device_web_sup,
                  ba_app,ba_device_sup,beamaudio]}].

main(Args) ->
    Root=filename:absname(filename:join([filename:dirname(escript:script_name()),"..",".."])),
    Ebin=filename:join(Root,"builds/intermediates/control/default/lib/ba_device/ebin"),
    Baseline=filename:join(Root,"tests/control/dependency-baseline.txt"),
    Rank=maps:from_list([{M,{N,L}} || {N,{L,Ms}} <- lists:zip(lists:seq(1,length(layers())),layers()),M <- Ms]),
    xref:start(s),xref:set_default(s,[{warnings,false}]),
    {ok,_}=xref:add_directory(s,Ebin),
    {ok,Modules}=xref:q(s,"AM"),
    Missing=[M || M <- Modules,not maps:is_key(M,Rank)],
    {ok,Edges}=xref:q(s,"ME"),
    Up=lists:usort([{From,To} || {From,To} <- Edges,
        {NF,_}<-[maps:get(From,Rank,{0,none})],{NT,_}<-[maps:get(To,Rank,{0,none})],NF>0,NT>NF]),
    Lines=[io_lib:format("~s -> ~s",[F,T]) || {F,T} <- Up],
    Now=lists:sort([lists:flatten(L) || L <- Lines]),
    Known=case file:read_file(Baseline) of
        {ok,B} -> lists:sort([binary_to_list(L) || L <- binary:split(B,<<"\n">>,[global,trim_all])]);
        _ -> []
    end,
    case Args of
        ["--list"] -> [io:format("~s~n",[L]) || L <- Now],halt(0);
        ["--update"] -> file:write_file(Baseline,[[L,"\n"] || L <- Now]),io:format("baseline: ~p violations~n",[length(Now)]),halt(0);
        _ -> ok
    end,
    New=Now--Known,Fixed=Known--Now,
    io:format("~p upward calls between modules (~p known); ~p modules in ~p layers~n",
              [length(Now),length(Known),maps:size(Rank),length(layers())]),
    [io:format("  fixed, remove from the baseline: ~s~n",[L]) || L <- Fixed],
    [io:format("FAIL new upward call: ~s~n",[L]) || L <- New],
    [io:format("FAIL module not in a layer: ~s~n",[M]) || M <- Missing],
    case New=:=[] andalso Missing=:=[] of true -> halt(0);false -> halt(1) end.
