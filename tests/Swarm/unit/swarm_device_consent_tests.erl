%% First consent increment: one Device ceiling, independent Session broadcasts.
-module(swarm_device_consent_tests).
-include_lib("eunit/include/eunit.hrl").

%% A new Device starts in strict; presets write real settings; advanced only reveals them.
presets_test() ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Old=[{device_default_preset,application:get_env(ba_device,device_default_preset)}],
    Dir=filename:join("/tmp","ba-presets-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$C)),
    application:unset_env(ba_device,device_default_preset),
    {ok,Sup}=swarm_device_sup:start_link(),unlink(Sup),
    try
        Snap=fun() -> swarm_device_config:snapshot() end,Pol=fun(K) -> maps:get(K,maps:get(policies,Snap())) end,
        ?assertEqual(strict,maps:get(preset,Snap())),
        ?assertEqual(no,Pol(rights_requests)),?assertEqual(ask,Pol(microphone)),?assertEqual(ask,Pol(location)),
        ?assertEqual(ask,Pol(inspect)),?assertEqual(ask,Pol(dsp)),
        ?assertNot(swarm_device_permission:allowed(inspect)),
        ?assertEqual(ask,Pol(on_air_requests)),?assertEqual(ask,Pol(speaker)),?assertEqual(ask,Pol(calibrate_speaker)),
        ?assertEqual(measure,swarm_device_config:calibration_role()),?assertNot(swarm_device_permission:allowed(record)),
        %% Settings change on request at once only in friendly, never in strict; under Ask the user is asked each time.
        ?assertEqual({error,refused},swarm_device_config:request_action(config_requests,<<"HOST">>,config_action(<<"0">>,<<"preset">>))),
        ok=swarm_device_config:policy(config_requests,ask,#{}),config_requests_ask_each_time(),ok=swarm_device_config:preset(strict,#{}),
        ?assertNot(maps:get(auto_accept,Snap())),?assertNot(maps:get(auto_grant,Snap())),
        ok=swarm_device_config:preset(friendly,#{}),
        ?assertEqual(friendly,maps:get(preset,Snap())),?assert(maps:get(auto_grant,Snap())),?assert(maps:get(auto_accept,Snap())),
        ?assertEqual(always,Pol(speaker)),?assertEqual(always,Pol(calibrate_microphone)),?assertEqual(always,Pol(location)),?assertEqual(always,Pol(microphone)),?assertEqual(always,Pol(playback_control)),
        ?assertEqual(always,Pol(inspect)),?assertEqual(always,Pol(dsp)),
        ?assertEqual(always,Pol(config_requests)),?assertEqual(ok,swarm_device_config:request_action(config_requests,<<"HOST">>,config_action(<<"4">>,<<"volume">>))),
        ?assert(swarm_device_permission:allowed(playback)),?assert(swarm_device_permission:allowed(record)),
        %% The microphone is approved, not opened: a button left on is switched off.
        ok=swarm_device_config:preset(strict,#{}),ok=swarm_settings:put(mic_live,true),
        ok=swarm_device_config:preset(friendly,#{}),?assertNot(swarm_settings:get(mic_live,false)),
        ?assertEqual(always,swarm_device_config:policy(on_air_requests)),
        ?assertEqual({error,invalid_configuration},swarm_device_config:preset(no_control,#{})),
        ok=swarm_device_config:preset(strict,#{}),
        ?assertNot(swarm_device_permission:allowed(playback)),?assertEqual(no,Pol(rights_requests)),
        %% advanced reveals and changes nothing; touching a setting by hand keeps it advanced.
        ok=swarm_device_config:preset(advanced,#{}),?assertEqual(advanced,maps:get(preset,Snap())),?assertEqual(no,Pol(rights_requests)),
        ok=swarm_device_config:preset(friendly,#{}),ok=swarm_device_config:policy(microphone,ask,#{}),
        ?assertEqual(advanced,maps:get(preset,Snap())),
        %% A preset that stops one grant and gives another still applies.
        ok=swarm_device_config:preset(strict,#{}),ok=swarm_device_config:policy(microphone,always,#{}),
        ok=swarm_device_config:preset(friendly,#{expected_revision => maps:get(revision,Snap()),request_id => <<"mixed">>}),
        ?assertEqual(friendly,maps:get(preset,Snap())),?assertEqual(always,Pol(microphone)),?assertEqual(always,Pol(speaker)),
        ?assertEqual({error,invalid_configuration},swarm_device_config:preset(nope,#{})),
        %% Strict for a while: keep remembers the settings, also over a restart, and kept restores them once.
        ok=swarm_device_config:preset(kept,#{}),?assertEqual(friendly,maps:get(preset,Snap())),
        ok=swarm_device_config:policy(location,no,#{}),ok=swarm_device_config:auto_accept(false,#{}),
        ok=swarm_device_config:policy(speaker,always,#{}),ok=swarm_device_config:policy(microphone,ask,#{}),
        View=fun() -> maps:with([policies,auto_accept,auto_grant,preset],Snap()) end,Mine=View(),
        ok=swarm_device_config:preset(strict,#{keep => true}),
        ?assertEqual(strict,maps:get(preset,Snap())),?assertEqual(ask,Pol(speaker)),?assertNot(swarm_device_permission:allowed(playback)),
        Strict=whereis(swarm_device_config),ok=gen_server:stop(Strict,shutdown,5000),
        (fun Back(0) -> error(not_restarted);Back(N) -> case whereis(swarm_device_config) of P when is_pid(P),P=/=Strict -> ok;_ -> receive after 10 -> Back(N-1) end end end)(100),
        ?assertEqual(strict,maps:get(preset,Snap())),
        ok=swarm_device_config:preset(kept,#{}),?assertEqual(Mine,View()),?assert(swarm_device_permission:allowed(playback)),
        ok=swarm_device_config:preset(strict,#{}),ok=swarm_device_config:preset(kept,#{}),?assertEqual(strict,maps:get(preset,Snap())),
        %% It survives a restart.
        ok=swarm_device_config:preset(friendly,#{}),Running=whereis(swarm_device_config),ok=gen_server:stop(Running,shutdown,5000),
        (fun Wait(0) -> error(not_restarted);Wait(N) -> case whereis(swarm_device_config) of P when is_pid(P),P=/=Running -> ok;_ -> receive after 10 -> Wait(N-1) end end end)(100),
        ?assertEqual(friendly,maps:get(preset,Snap())),?assert(maps:get(auto_grant,Snap())),
        %% A Strict saved when it refused more things asks now.
        ok=swarm_settings:put(automation,#{preset => tight,choices => #{rights_requests => no,microphone => no,inspect => no,location => no,dsp => no}}),
        ok=swarm_settings:put(consent,maps:map(fun(_,_) -> false end,swarm_device_config:consent())),
        Older=whereis(swarm_device_config),ok=gen_server:stop(Older,shutdown,5000),wait_config(Older,100),
        ?assertMatch(#{preset := strict},swarm_settings:get(automation,#{})),
        ?assertEqual(strict,maps:get(preset,Snap())),?assertEqual(no,Pol(rights_requests)),?assertEqual(no,Pol(config_requests)),
        [?assertEqual(ask,Pol(K)) || K <- [microphone,inspect,location,dsp]],
        %% A Device saved in Wild starts in Friendly.
        ok=swarm_settings:put(automation,#{preset => no_control,auto_accept => true,auto_grant => true,choices => #{location => no}}),
        Second=whereis(swarm_device_config),ok=gen_server:stop(Second,shutdown,5000),
        (fun Again(0) -> error(not_restarted);Again(N) -> case whereis(swarm_device_config) of P when is_pid(P),P=/=Second -> ok;_ -> receive after 10 -> Again(N-1) end end end)(100),
        ?assertEqual(friendly,maps:get(preset,Snap())),?assert(maps:get(auto_accept,Snap())),?assertEqual(always,Pol(location))
    after
        gen_server:stop(Sup,shutdown,5000),file:del_dir_r(Dir),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        [case V of undefined -> application:unset_env(ba_device,K);{ok,X} -> application:set_env(ba_device,K,X) end || {K,V} <- Old]
    end.

device_wide_consent_test() ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Old=[{device_default_preset,application:get_env(ba_device,device_default_preset)}],
    Dir=filename:join("/tmp","ba-consent-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$B)),
    %% These tests start from the plain defaults; the presets have their own test below.
    application:set_env(ba_device,device_default_preset,advanced),
    {ok,Sup}=swarm_device_sup:start_link(),unlink(Sup),
    try
        ?assertNot(maps:get(speaker,ba_audio_controls:consent())),
        A=maps:get(session_id,swarm_sessions:request(#{<<"method">> => <<"new_session">>})),
        B=maps:get(session_id,swarm_sessions:request(#{<<"method">> => <<"new_session">>})),
        In=fun(Id,F) -> swarm_session_scope:run(Id,F) end,
        Default=whereis(swarm_device_config),
        ?assertEqual(Default,In(A,fun() -> whereis(swarm_device_config) end)),
        ?assertEqual(Default,In(B,fun() -> whereis(swarm_device_config) end)),
        ok=In(A,fun() -> ba_audio_controls:capability(microphone,true) end),
        ?assert(maps:get(microphone,In(B,fun ba_audio_controls:consent/0))),
        ok=In(A,fun() -> ba_audio_controls:capability(broadcast,true) end),
        ?assert(maps:get(broadcast,In(A,fun ba_audio_controls:consent/0))),
        ?assertNot(maps:get(broadcast,In(B,fun ba_audio_controls:consent/0))),
        %% A supervised Session process inherits its scope from its parents.
        %% It must still be able to read Device-wide consent without a call.
        Parent=self(),Join=In(A,fun() -> swarm_session_scope:whereis(swarm_join) end),
        _=sys:replace_state(Join,fun(State) ->
            Parent ! {worker_consent,swarm_session_scope:current(),ba_audio_controls:consent()},State
        end),
        receive {worker_consent,A,Consent} -> ?assertMatch(#{microphone := true,broadcast := true},Consent)
        after 1000 -> error(no_worker_consent) end,
        ok=In(B,fun() -> ba_audio_controls:capability(microphone,false) end),
        ?assertNot(maps:get(microphone,In(A,fun ba_audio_controls:consent/0))),
        ?assertEqual({error,local_approval_required},swarm_device_config:undo(#{})),
        ?assertNot(maps:get(can_undo,swarm_device_config:snapshot())),
        ok=swarm_device_config:change(#{speaker => true,calibrate_speaker => true},#{}),
        swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => A}),
        ?assert(maps:get(speaker,In(B,fun ba_audio_controls:consent/0))),
        ok=gen_server:stop(Default),
        %% The root restarts its single permission owner; the Device returns to the state it was in.
        wait_config(Default,50),
        ?assert(maps:get(speaker,swarm_device_config:consent())),?assert(maps:get(calibrate_speaker,swarm_device_config:consent())),
        ?assertNot(maps:get(microphone,swarm_device_config:consent())),
        ?assertEqual({error,nothing_to_redo},swarm_device_config:redo(#{})),
        ok=swarm_device_config:change(#{speaker => false,calibrate_speaker => false},#{}),
        %% Policies: ask is the default, always is the grant, no is remembered.
        Policies=fun() -> maps:get(policies,swarm_device_config:snapshot()) end,
        ?assertEqual(always,maps:get(inspect,Policies())),
        ?assert(lists:all(fun(V) -> V=:=ask end,maps:values(maps:remove(inspect,Policies())))),
        ok=swarm_device_config:policy(microphone,always,#{}),
        ?assert(maps:get(microphone,swarm_device_config:consent())),?assertEqual(always,maps:get(microphone,Policies())),
        ok=swarm_device_config:policy(microphone,no,#{}),
        ?assertNot(maps:get(microphone,swarm_device_config:consent())),?assertEqual(no,maps:get(microphone,Policies())),
        ok=swarm_device_config:policy(microphone,ask,#{}),
        ?assertNot(maps:get(microphone,swarm_device_config:consent())),?assertEqual(ask,maps:get(microphone,Policies())),
        ok=swarm_device_config:policy(calibrate_microphone,always,#{}),
        ?assert(swarm_device_permission:allowed(calibrate_microphone)),?assertNot(swarm_device_permission:allowed(calibrate_speaker)),
        %% The one Calibration control changes both resources in one edit.
        CalibrationRevision=maps:get(revision,swarm_device_config:snapshot()),
        ok=swarm_device_config:policy(calibration,always,#{expected_revision => CalibrationRevision}),
        ?assertEqual(CalibrationRevision+1,maps:get(revision,swarm_device_config:snapshot())),
        ?assert(swarm_device_permission:allowed(calibrate_microphone)),?assert(swarm_device_permission:allowed(calibrate_speaker)),
        ok=swarm_device_config:policy(calibration,no,#{}),
        ?assertEqual(no,maps:get(calibrate_microphone,Policies())),?assertEqual(no,maps:get(calibrate_speaker,Policies())),
        ?assertNot(swarm_device_permission:allowed(calibrate_microphone)),?assertNot(swarm_device_permission:allowed(calibrate_speaker)),
        ok=swarm_device_config:policy(calibration,ask,#{}),
        ?assertEqual(ask,maps:get(calibrate_microphone,Policies())),?assertEqual(ask,maps:get(calibrate_speaker,Policies())),
        %% Answering other Devices' on-air requests grants this Device nothing.
        ok=swarm_device_config:policy(on_air_requests,always,#{}),?assertEqual(always,swarm_device_config:policy(on_air_requests)),
        ?assertNot(maps:is_key(on_air_requests,swarm_device_config:consent())),
        ok=swarm_device_config:policy(on_air_requests,ask,#{}),?assertEqual(ask,swarm_device_config:policy(on_air_requests)),
        ?assertEqual({error,invalid_configuration},swarm_device_config:policy(broadcast,always,#{})),
        ?assertEqual({error,invalid_configuration},swarm_device_config:policy(microphone,sometimes,#{})),
        %% The top switch grants everything and leaves each stored choice alone.
        ok=swarm_device_config:policy(microphone,no,#{}),ok=swarm_device_config:policy(calibrate_microphone,ask,#{}),
        ok=swarm_device_config:policy(speaker,always,#{}),Before=Policies(),
        ok=swarm_device_config:auto_accept(true,#{}),
        ?assert(maps:get(auto_accept,swarm_device_config:snapshot())),?assertEqual(Before,Policies()),
        ?assert(swarm_device_permission:allowed(record)),?assert(swarm_device_permission:allowed(calibrate_speaker)),
        %% Requests for rights have their own switch.
        ?assertEqual(ask,swarm_device_config:policy(on_air_requests)),
        ok=swarm_device_config:policy(speaker,no,#{}),?assert(swarm_device_permission:allowed(playback)),
        ok=swarm_device_config:auto_accept(false,#{}),
        ?assertNot(maps:get(auto_accept,swarm_device_config:snapshot())),
        ?assertEqual(Before#{speaker := no},Policies()),
        ?assertNot(swarm_device_permission:allowed(record)),?assertNot(swarm_device_permission:allowed(playback)),
        ?assertEqual(ask,swarm_device_config:policy(on_air_requests)),
        %% Location is a recorded choice; it never becomes a consent flag.
        ok=swarm_device_config:policy(location,always,#{}),?assertEqual(always,swarm_device_config:policy(location)),
        ?assertNot(maps:is_key(location,swarm_device_config:consent())),
        %% Auto grant answers every request for a right and leaves the choices under it alone.
        ok=swarm_device_config:policy(rights_requests,no,#{}),Grants=Policies(),
        ok=swarm_device_config:auto_grant(true,#{}),
        ?assert(maps:get(auto_grant,swarm_device_config:snapshot())),?assertEqual(Grants,Policies()),
        ?assertEqual(always,swarm_device_config:policy(on_air_requests)),?assertEqual(always,swarm_device_config:policy(rights_requests)),
        ?assertNot(swarm_device_permission:allowed(record)),
        ok=swarm_device_config:auto_grant(false,#{}),
        ?assertEqual(no,swarm_device_config:policy(rights_requests)),?assertEqual(ask,swarm_device_config:policy(on_air_requests)),
        %% Every setting survives a restart: choices, both switches, grants and ON AIR.
        ok=swarm_device_config:policy(microphone,always,#{}),ok=swarm_device_config:auto_grant(true,#{}),
        ok=swarm_device_config:policy(location,no,#{}),ok=swarm_device_config:change(#{broadcast => true},#{}),
        Before2=Policies(),Consent2=swarm_device_config:consent(),Running=whereis(swarm_device_config),
        ok=gen_server:stop(Running,shutdown,5000),wait_config(Running,50),
        ?assertEqual(Before2,Policies()),?assert(maps:get(auto_grant,swarm_device_config:snapshot())),
        ?assertNot(maps:get(auto_accept,swarm_device_config:snapshot())),
        ?assertEqual(always,swarm_device_config:policy(rights_requests)),
        ?assertEqual(Consent2,swarm_device_config:consent()),?assert(maps:get(broadcast,swarm_device_config:consent())),
        ok=swarm_device_config:auto_accept(true,#{}),Consent3=swarm_device_config:consent(),
        Running2=whereis(swarm_device_config),ok=gen_server:stop(Running2,shutdown,5000),wait_config(Running2,50),
        ?assert(maps:get(auto_accept,swarm_device_config:snapshot())),?assertEqual(Consent3,swarm_device_config:consent()),
        ?assert(maps:get(speaker,swarm_device_config:consent()))
    after
        gen_server:stop(Sup,shutdown,5000),file:del_dir_r(Dir),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        [case V of undefined -> application:unset_env(ba_device,K);{ok,X} -> application:set_env(ba_device,K,X) end || {K,V} <- Old]
    end.
wait_config(_,0) -> error(config_not_restarted);
wait_config(Old,N) -> case whereis(swarm_device_config) of
    P when is_pid(P),P=/=Old -> ok;
    _ -> receive after 10 -> wait_config(Old,N-1) end
end.

config_action(Id,Kind) -> #{id => Id,kind => Kind,wants => <<"set the volume to 85%">>,deadline => erlang:monotonic_time(millisecond)+60000}.
config_requests_ask_each_time() ->
    Ask=fun(Id,Kind) -> swarm_device_config:request_action(config_requests,<<"HOST">>,config_action(Id,Kind)) end,
    Shown=fun() -> lists:sort([Id || #{key := config_requests,id := Id,wants := _} <- maps:get(requests,swarm_device_config:snapshot())]) end,
    {error,waiting_for_approval}=Ask(<<"1">>,<<"volume">>),{error,waiting_for_approval}=Ask(<<"2">>,<<"preset">>),
    {error,waiting_for_approval}=Ask(<<"3">>,<<"volume">>),
    ?assertEqual([<<"2">>,<<"3">>],Shown()),
    {ok,#{kind := <<"volume">>}}=swarm_device_config:answer_action(config_requests,<<"3">>,true),
    {ok,_}=swarm_device_config:answer_action(config_requests,<<"2">>,false),
    {error,waiting_for_approval}=Ask(<<"5">>,<<"volume">>),{ok,_}=swarm_device_config:answer_action(config_requests,<<"5">>,false),
    ?assertEqual([],Shown()).
