%% Boot the combined BEAM Audio Device in its own VM.
-module(ba_cli_device).
-export([boot/0]).

boot() ->
    [Dir,Instance,Root]=init:get_plain_arguments(),
    %% A dedicated handler survives Elixir Logger startup; its default
    %% handler replaces a file handler named default, losing runtime reports.
    os:putenv("BA_STATE_DIR",Dir),
    ba_bridge:file_log(),
    try
        nonode@nohost=node(),
        Launch=filename:join(Dir,"launch.json"),{ok,B}=file:read_file(Launch),C=json:decode(B),
        true=list_to_binary(Instance)=:=maps:get(<<"instance">>,C),ok=ba_cli_store:remove(Launch),
        {ok,_}=application:ensure_all_started(crypto),
        Seed=ba_cli_store:identity(Dir),os:putenv("BA_IDENTITY_SEED",binary_to_list(Seed)),os:putenv("BA_STATE_DIR",Dir),
        os:putenv("BA_APP_PID",os:getpid()),
        %% The master settings the CLI build copied (Swarm_src/base/configuration/device.config).
        Master=filename:join([Root,"builds","CLI","device.config"]),
        %% A launcher that set BA_DEFAULT_SETTINGS (even to nothing) keeps its choice.
        case {os:getenv("BA_DEFAULT_SETTINGS"),filelib:is_regular(Master)} of
            {false,true} -> os:putenv("BA_DEFAULT_SETTINGS",Master);
            _ -> ok
        end,
        os:putenv("BA_DEVICE_NAME",case maps:get(<<"observer">>,C,false) of
            true -> ba_device_label:os_name();false -> case maps:is_key(<<"web">>,C) of
                true -> ba_device_label:os_name();false -> binary_to_list(maps:get(<<"name">>,C)) end end),
        %% The native audio engine is the only audio path: the core build's binary.
        case os:getenv("BA_AUDIO_ENGINE") of
            false -> os:putenv("BA_AUDIO_ENGINE",ba_audio_engine:program(filename:join(Root,"builds")));_ -> ok
        end,
        ok=application:load(ba_device),
        ok=swarm_device_state:configure(#{platform => case os:type() of {win32,_} -> windows;_ -> mac end}),
        case maps:get(<<"observer">>,C,false) of
            true -> application:set_env(ba_device,audio_automation,false),application:set_env(ba_device,session_observer,true);
            false -> ok
        end,
        %% --relay-only: ExICE gathers only TURN relay candidates for neighbour paths.
        case maps:get(<<"relay_only">>,C,false) of
            true -> Ice=application:get_env(ba_device,direct_ice_options,[]),
                application:set_env(ba_device,direct_ice_options,[{ice_transport_policy,relay}|proplists:delete(ice_transport_policy,Ice)]);
            false -> ok
        end,
        {ok,Startup}=beamaudio:start(#{consent => startup_consent(C),session => startup_session(C)}),
        application:set_env(ba_device_web,ai_handler,ba_cli_ai),
        application:set_env(ba_device_web,ai_root,Root),
        case maps:find(<<"web">>,C) of
            {ok,Web} -> #{error := null}=swarm_cli_device:start_web(Root,Web);
            error -> ok
        end,
        Public=maps:without([<<"invitation">>],C),
        Features=[automatic_response || ba_response_setting:controller()=/=undefined]++
                 [calibration_solver || is_pid(whereis(ba_calibration_provider))],
        Config=Public#{features => Features,root => Root,dir => Dir,startup_error => maps:get(<<"error">>,Startup,null)},
        {ok,_}=supervisor:start_child(ba_device_sup,swarm_cli_device:child_spec(Config)),
        %% Without its Device this runtime would only hold the web port, with no
        %% record left by which to stop it.
        Device=monitor(process,ba_device_sup),
        receive {'DOWN',Device,process,_,_} -> init:stop(1) end
    catch Class:Reason:Stack ->
        %% Do not print launch arguments, credentials or private key material.
        Trace=[{M,F,A,proplists:get_value(line,Info)} || {M,F,A,Info} <- Stack,is_integer(A)],
        logger:set_primary_config(level,error),
        logger:error("CLI startup failed: ~p ~p ~p",[Class,safe_reason(Reason),Trace]),
        logger_std_h:filesync(state_file),
        ba_cli_store:remove(filename:join(Dir,"running.json")),init:stop(1)
    end.
startup_consent(#{<<"enabled">> := null}) -> #{};
startup_consent(#{<<"enabled">> := Enabled}) ->
    #{speaker => lists:member(<<"speaker">>,Enabled),microphone => lists:member(<<"microphone">>,Enabled),
      broadcast => lists:member(<<"broadcast">>,Enabled)}.
startup_session(#{<<"mode">> := <<"idle">>}) -> undefined;
startup_session(#{<<"mode">> := <<"create">>,<<"name">> := Name,<<"reception">> := Reception}) ->
    Url=case Reception of null -> ba_invitation:default_reception();_ -> Reception end,
    #{<<"method">> => <<"create_session">>,<<"name">> => Name,<<"receptions">> => [Url]};
startup_session(#{<<"mode">> := <<"join">>,<<"invitation">> := Link,<<"reception">> := Reception}) ->
    Request=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link},
    case Reception of null -> Request;_ -> Request#{<<"reception">> => Reception} end.
safe_reason({badmatch,{error,R}}) when is_atom(R) -> {badmatch,R};
safe_reason(R) when is_atom(R) -> R;
safe_reason(_) -> startup_failed.
