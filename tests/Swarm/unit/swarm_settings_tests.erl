-module(swarm_settings_tests).
-include_lib("eunit/include/eunit.hrl").

%% Changes reach the file soon after they happen, as plain text, and come back after a restart.
saved_as_text_and_restored_test() -> fixture(fun(Dir) ->
    ok=swarm_settings:put(automation,#{auto_accept => true}),ok=swarm_settings:put(name,<<"Living room">>),
    %% Observe the automatic write without forcing it with flush/0.
    ?assert(ba_test_wait:until(fun() -> filelib:is_regular(filename:join(Dir,"user.device.config")) end)),
    {ok,Terms}=file:consult(filename:join(Dir,"user.device.config")),
    ?assertEqual(#{auto_accept => true},proplists:get_value(automation,Terms)),
    restart(),
    ?assertEqual(<<"Living room">>,swarm_settings:get(name,undefined)),
    ?assertEqual(43,swarm_settings:update(count,fun(N) -> N+1 end,42))
end).

%% The file's name until 2026-12-28. Nothing the person set is lost; a copy of the
%% master's launch configuration is, so that later masters count.
earlier_name_moves_test() -> fixture(fun(Dir) ->
    New=filename:join(Dir,"user.device.config"),Old=filename:join(Dir,"device.config"),Master=filename:join(Dir,"master.config"),
    Start=fun(Text) ->
        gen_server:stop(swarm_settings),_=file:delete(New),ok=file:write_file(Old,Text),
        ?assertEqual(Old,swarm_settings:saved_file(Dir)),
        {ok,_}=swarm_settings:start_link(),
        ?assertEqual(New,swarm_settings:saved_file(Dir)),?assertNot(filelib:is_regular(Old)),
        {ok,Terms}=file:consult(New),lists:sort(Terms)
    end,
    ok=file:write_file(Master,<<"{runtime,#{neighbour_target => 7}}.\n{muted,false}.\n">>),
    os:putenv("BA_DEFAULT_SETTINGS",Master),
    try
        ?assertEqual([{muted,false},{name,<<"Kitchen">>}],
            Start(<<"{runtime,#{neighbour_target => 7}}.\n{muted,false}.\n{name,<<\"Kitchen\">>}.\n">>)),
        ?assertEqual(7,swarm_settings:app(neighbour_target,0)),
        ?assertEqual([{runtime,#{neighbour_target => 5}}],Start(<<"{runtime,#{neighbour_target => 5}}.\n">>)),
        %% The new name wins over a file an older build wrote later.
        ok=file:write_file(Old,<<"{name,<<\"Older\">>}.\n">>),restart(),
        ?assertEqual(undefined,swarm_settings:get(name,undefined)),?assert(filelib:is_regular(Old)),
        %% A broken file is kept aside under its own name.
        gen_server:stop(swarm_settings),ok=file:delete(New),ok=file:write_file(Old,<<"{broken">>),{ok,_}=swarm_settings:start_link(),
        ?assert(filelib:is_regular(Old++".broken"))
    after os:unsetenv("BA_DEFAULT_SETTINGS"),restart() end
end).

%% Bridge and Reach apply at once, and wrong values are refused.
bridge_settings_are_live_test() -> fixture(fun(_) ->
    ?assertMatch({ok,#{restart_required := false}},swarm_settings:configure(<<"bridge">>,true)),
    ?assertMatch({ok,#{restart_required := false}},swarm_settings:configure(<<"reach">>,3)),
    ?assertEqual({true,3},{swarm_settings:get(bridge,false),swarm_settings:get(reach,0)}),
    ?assertMatch({ok,#{value := 3}},swarm_settings:lookup(<<"reach">>)),
    ?assertMatch({error,_},swarm_settings:configure(<<"reach">>,9)),
    ?assertMatch({error,_},swarm_settings:configure(<<"bridge">>,1))
end).

%% A crash loses at most the last ?DELAY ms; an orderly stop loses nothing.
stop_writes_pending_changes_test() -> fixture(fun(_) ->
    ok=swarm_settings:put(on_air,true),gen_server:stop(swarm_settings),{ok,_}=swarm_settings:start_link(),
    ?assertEqual(true,swarm_settings:get(on_air,undefined))
end).

%% A file the person broke is kept aside; the Device starts from defaults.
unreadable_file_is_kept_aside_test() -> fixture(fun(Dir) ->
    Path=filename:join(Dir,"user.device.config"),
    gen_server:stop(swarm_settings),ok=file:write_file(Path,<<"{broken">>),{ok,_}=swarm_settings:start_link(),
    ?assertEqual(undefined,swarm_settings:get(on_air,undefined)),
    ?assert(filelib:is_regular(Path++".broken"))
end).

%% Launch configuration: the file overrides environment and application settings; secrets never come from it.
file_overrides_launch_configuration_test() -> fixture(fun(_) ->
    os:putenv("BA_SETTINGS_TEST","from-env"),application:set_env(ba_device,settings_test,from_app),
    ?assertEqual("from-env",swarm_settings:env("BA_SETTINGS_TEST")),?assertEqual(from_app,swarm_settings:app(settings_test,none)),
    ok=swarm_settings:put(environment,#{"BA_SETTINGS_TEST" => "from-file","BA_IDENTITY_SEED" => "not-a-secret-source"}),
    ok=swarm_settings:put(runtime,#{settings_test => from_file}),
    ?assertEqual("from-file",swarm_settings:env("BA_SETTINGS_TEST")),?assertEqual(from_file,swarm_settings:app(settings_test,none)),
    ?assertEqual(os:getenv("BA_IDENTITY_SEED"),swarm_settings:env("BA_IDENTITY_SEED")),
    os:unsetenv("BA_SETTINGS_TEST"),application:unset_env(ba_device,settings_test)
end).

%% The master settings give every Device its defaults without being copied into its file.
master_defaults_test() -> fixture(fun(Dir) ->
    Master=filename:join(Dir,"master.config"),
    ok=file:write_file(Master,<<"{runtime,#{neighbour_target => 7}}.\n{theme,dark}.\n">>),
    os:putenv("BA_DEFAULT_SETTINGS",Master),
    try
        restart(),
        ?assertEqual(dark,swarm_settings:get(theme,undefined)),
        ?assertEqual({ok,7},{ok,swarm_settings:app(neighbour_target,0)}),
        ok=swarm_settings:put(theme,light),ok=swarm_settings:flush(),
        ?assertEqual(light,swarm_settings:get(theme,undefined)),
        {ok,Terms}=file:consult(filename:join(Dir,"user.device.config")),
        ?assertEqual(undefined,proplists:get_value(runtime,Terms)),
        ?assertEqual(light,proplists:get_value(theme,Terms)),
        ok=file:write_file(Master,<<"{broken">>),restart(),
        ?assertEqual(light,swarm_settings:get(theme,undefined))
    after os:unsetenv("BA_DEFAULT_SETTINGS"),restart() end
end).

%% Settings live outside any Session scope: the change reaches the subscribers
%% in every scope, and only after the new value can be read.
live_audio_buttons_notify_after_the_write_test() -> fixture(fun(_) ->
    {ok,Pg}=pg:start_link(swarm_published_state),
    ok=pg:join(swarm_published_state,{some_session,audio_changed},self()),
    try
        ok=swarm_settings:put(mic_live,true),
        audio_setting_changed(mic_live,true),
        ok=swarm_settings:put(mic_live,true),
        ok=swarm_settings:put(name,<<"Not an audio input">>),
        receive {published_state,_,audio_changed,_} -> error(unchanged_audio_input) after 0 -> ok end,
        ?assertEqual(true,swarm_settings:update(muted,fun(X) -> not X end,false)),
        audio_setting_changed(muted,true)
    after unlink(Pg),exit(Pg,shutdown) end
end).

audio_setting_changed(Key,Value) ->
    receive
        {published_state,some_session,audio_changed,_} -> ?assertEqual(Value,swarm_settings:get(Key,undefined))
    after 1000 -> error(no_audio_setting_event) end.

restart() -> gen_server:stop(swarm_settings),{ok,_}=swarm_settings:start_link(),ok.
fixture(F) ->
    Old=os:getenv("BA_STATE_DIR"),
    Dir=filename:join("/tmp","ba-settings-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),{ok,_}=swarm_settings:start_link(),
    try F(Dir) after
        try gen_server:stop(swarm_settings) catch exit:_ -> ok end,file:del_dir_r(Dir),
        case Old of false -> os:unsetenv("BA_STATE_DIR");_ -> os:putenv("BA_STATE_DIR",Old) end
    end.

binary_runtime_key_survives_restart_test() -> fixture(fun(_) ->
    ok=swarm_settings:put(runtime,#{<<"neighbour_target">> => 5}),
    ?assertEqual({ok,5},swarm_settings:app(neighbour_target)),
    {ok,_}=swarm_settings:configure(<<"neighbour_target">>,7),
    restart(),
    ?assertEqual(#{<<"neighbour_target">> => 7},swarm_settings:get(runtime,#{})),
    ?assertMatch({ok,#{value := 7}},swarm_settings:lookup(<<"neighbour_target">>))
end).
