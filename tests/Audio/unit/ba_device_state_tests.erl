-module(ba_device_state_tests).
-include_lib("eunit/include/eunit.hrl").
contract_is_scoped_to_receiver_and_source_test() ->
    Id=ba_subscription:contract(<<"session">>,<<"publisher">>,#{receiver => <<"one">>,source => <<"mic">>}),
    ?assert(swarm_hex:valid(Id,32)),
    ?assertEqual(Id,ba_subscription:contract(<<"session">>,<<"publisher">>,#{receiver => <<"one">>,source => <<"mic">>})),
    ?assertNotEqual(Id,ba_subscription:contract(<<"session">>,<<"publisher">>,#{receiver => <<"two">>,source => <<"mic">>})),
    ?assertNotEqual(Id,ba_subscription:contract(<<"session">>,<<"publisher">>,#{receiver => <<"one">>,source => <<"output">>})).
capability_reports_real_work_instead_of_permission_alone_test() ->
    Old=[{K,application:get_env(ba_device,K)} || K <- [audio_automation]],
    try
        application:set_env(ba_device,audio_automation,true),
        ba_test_consent:with(#{speaker => true,microphone => true},fun() ->
        S=#{active => #{},enabled => false,instance => binary:copy(<<"A">>,32),revision => 0,
            audio => #{speaker => #{state => ready},microphone => #{state => error},broadcast => #{state => disabled}}},
        {reply,Caps,_}=ba_session_device_handler:handle_call(capabilities,undefined,S),
        A=maps:get(<<"audio">>,Caps),
        ?assertMatch(#{<<"consent">> := true,<<"available">> := true},maps:get(<<"speaker">>,A)),
        ?assertMatch(#{<<"consent">> := true,<<"available">> := false},maps:get(<<"microphone">>,A)),
        ?assertMatch(#{<<"consent">> := false,<<"available">> := false},maps:get(<<"broadcast">>,A))
        end)
    after restore(Old) end.
exclusions_are_memory_only_test() ->
    ets:new(swarm_session_state,[named_table,public]),
    try
        Id=binary:copy(<<"A">>,64),?assertNot(swarm_exclusions:excluded(Id)),
        ok=swarm_device_store:save(session_exclusions,[Id]),?assert(swarm_exclusions:excluded(Id)),
        ets:delete(swarm_session_state),?assertNot(swarm_exclusions:excluded(Id))
    after
        case ets:whereis(swarm_session_state) of undefined -> ok;_ -> ets:delete(swarm_session_state) end
    end.
restore(Entries) -> [case V of undefined -> application:unset_env(ba_device,K);{ok,X} -> application:set_env(ba_device,K,X) end || {K,V} <- Entries],ok.

apple_configuration_preserves_session_memory_test_() ->
    [?_test(apple_configuration_preserves_session_memory(Platform)) || Platform <- ["mac","ios"]].
apple_configuration_preserves_session_memory(PlatformName) ->
    Keys=[audio_automation,audio_capture_sources],
    Old=[{K,application:get_env(ba_device,K)} || K <- Keys],
    Platform=os:getenv("BA_PLATFORM"),State=os:getenv("BA_STATE_DIR"),
    Dir=filename:join("/tmp","ba-apple-memory-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),
    try
        [ok=file:write_file(filename:join(Dir,F),<<"saved session policy">>) || F <- ["held_privileges.term","identity.term","session_connection.term"]],
        os:putenv("BA_PLATFORM",PlatformName),os:putenv("BA_STATE_DIR",Dir),
        ok=ba_device_state:configure(),
        ?assertEqual({ok,[broadcast,microphone]},
                     application:get_env(ba_device,audio_capture_sources)),
        ?assertEqual({ok,true},application:get_env(ba_device,audio_automation)),
        ?assert(filelib:is_file(filename:join(Dir,"session_connection.term"))),
        ?assertEqual({ok,<<"saved session policy">>},file:read_file(filename:join(Dir,"held_privileges.term"))),
        ?assert(filelib:is_file(filename:join(Dir,"identity.term")))
    after
        restore(Old),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- [{"BA_PLATFORM",Platform},{"BA_STATE_DIR",State}]],
        file:del_dir_r(Dir)
    end.

%% Capture the platform cannot provide is reported up front for every UI.
unavailable_capabilities_from_capture_sources_test() ->
    Old=application:get_env(ba_device,audio_capture_sources),
    try
        application:set_env(ba_device,audio_capture_sources,[broadcast,microphone]),
        %% Track control drives Music, so it exists only on a Mac.
        ?assertEqual(case os:type() of {unix,darwin} -> [];_ -> [<<"playback_control">>] end,
                     maps:keys(ba_audio_controls:unavailable())),
        application:set_env(ba_device,audio_capture_sources,[microphone]),
        %% Without system audio there is nothing to control playback of either.
        ?assertEqual([<<"broadcast">>,<<"playback_control">>],lists:sort(maps:keys(ba_audio_controls:unavailable()))),
        %% A platform without an engine shell sends nothing.
        application:unset_env(ba_device,audio_capture_sources),
        ?assertEqual([<<"broadcast">>,<<"microphone">>,<<"playback_control">>],lists:sort(maps:keys(ba_audio_controls:unavailable())))
    after case Old of undefined -> application:unset_env(ba_device,audio_capture_sources);{ok,V} -> application:set_env(ba_device,audio_capture_sources,V) end end.

%% Windows sends system audio (process loopback) and its microphone, like the Apple apps.
windows_configuration_enables_native_capture_test() ->
    Keys=[audio_automation,audio_capture_sources],
    Old=[{K,application:get_env(ba_device,K)} || K <- Keys],
    try
        ok=ba_device_state:configure(#{platform => windows}),
        ?assertEqual({ok,[broadcast,microphone]},application:get_env(ba_device,audio_capture_sources)),
        ?assertEqual({ok,true},application:get_env(ba_device,audio_automation))
    after restore(Old)
    end.

%% Without the audio engine an Android app must not offer audio in either direction.
android_configuration_offers_no_audio_test() ->
    Keys=[audio_automation,audio_capture_sources],
    Old=[{K,application:get_env(ba_device,K)} || K <- Keys],
    Platform=os:getenv("BA_PLATFORM"),
    try
        os:putenv("BA_PLATFORM","android"),
        ok=ba_device_state:configure(),
        ?assertEqual({ok,[]},application:get_env(ba_device,audio_capture_sources)),
        ?assertEqual({ok,false},application:get_env(ba_device,audio_automation)),
        ?assertMatch(#{<<"broadcast">> := _,<<"microphone">> := _,<<"speaker">> := _},ba_audio_controls:unavailable()),
        %% With it, the speaker and microphone; never other apps' sound.
        os:putenv("BA_AUDIO_ENGINE_SOCKET","/nonexistent/engine.sock"),
        ok=ba_device_state:configure(),
        ?assertEqual({ok,[microphone]},application:get_env(ba_device,audio_capture_sources)),
        ?assertEqual({ok,true},application:get_env(ba_device,audio_automation)),
        ?assert(ba_audio_engine:available()),
        With=ba_audio_controls:unavailable(),
        ?assertMatch(#{<<"broadcast">> := _},With),
        ?assertNot(maps:is_key(<<"speaker">>,With) orelse maps:is_key(<<"microphone">>,With))
    after
        os:unsetenv("BA_AUDIO_ENGINE_SOCKET"),
        restore(Old),
        case Platform of false -> os:unsetenv("BA_PLATFORM");_ -> os:putenv("BA_PLATFORM",Platform) end
    end.

engine_program_has_the_platform_suffix_test() ->
    Expected=case os:type() of {win32,_} -> "ba_audio_engine.exe";_ -> "ba_audio_engine" end,
    ?assertEqual(filename:join(["b","Audio",Expected]),ba_audio_engine:program("b")).

combined_snapshot_preserves_network_rows_test() ->
    Old=os:getenv("BA_IDENTITY_SEED"),
    try
        os:putenv("BA_IDENTITY_SEED",binary_to_list(swarm_hex:random(32))),
        ba_test_consent:with(#{},fun() ->
            Self=swarm_authentication:device_id(),
            ?assertMatch(#{devices := [],audio := #{},session_volume := null},swarm_device_state:application_snapshot()),
            Publish=fun(Key,Value) ->
                ok=swarm_published_state:open(Key),
                swarm_local_graph:publish(Key,Value,Value)
            end,
            Publish(swarm_join_state,#{state => active,consent => #{broadcast => true}}),
            Publish(swarm_membership_state,#{status => #{state => authorized,members => [Self]},privileges => #{}}),
            #{devices := [Peer]}=swarm_device_state:network(),
            View=swarm_device_state:application_snapshot(),
            ?assertNot(maps:is_key(connected_neighbours,View)),
            ?assertMatch(#{consent := #{broadcast := true},session := #{activity := empty},
                devices := [#{id := Self,playback := #{playing := false},playback_control := null,has_error := false}]},View),
            ?assertEqual(Peer,maps:with(maps:keys(Peer),hd(maps:get(devices,View))))
        end)
    after
        case Old of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",Old) end
    end.
