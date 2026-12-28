-module(swarm_device_config_tests).
-include_lib("eunit/include/eunit.hrl").

%% Ask raises one request per requester; the user's Allow turns the use on,
%% Decline stops that requester asking until the policy changes; No refuses.
ask_requests_wait_for_this_devices_answer_test() -> fixture(fun(_) ->
    Key=calibrate_speaker,ok=swarm_device_config:policy(Key,ask,#{}),
    Pending=fun() -> [maps:get(from,R) || R <- maps:get(requests,swarm_device_config:snapshot()),maps:get(key,R)=:=Key] end,
    ?assertEqual({error,waiting_for_approval},swarm_device_config:request(Key,<<"PEER">>)),
    ?assertEqual({error,waiting_for_approval},swarm_device_config:request(Key,<<"PEER">>)),
    ?assertEqual([<<"PEER">>],Pending()),
    ok=swarm_device_config:answer(Key,false,#{}),
    ?assertEqual([],Pending()),
    ?assertEqual({error,declined},swarm_device_config:request(Key,<<"PEER">>)),
    ?assertEqual({error,waiting_for_approval},swarm_device_config:request(Key,<<"local">>)),
    ok=swarm_device_config:answer(Key,true,#{}),
    ?assert(maps:get(Key,ba_audio_controls:consent())),
    ?assertEqual(ok,swarm_device_config:request(Key,<<"PEER">>)),
    ?assertEqual([],Pending()),
    ok=swarm_device_config:policy(Key,no,#{}),
    ?assertNot(maps:get(Key,ba_audio_controls:consent())),
    ?assertEqual({error,refused},swarm_device_config:request(Key,<<"OTHER">>)),
    %% A policy change starts over: an earlier decline asks again under Ask.
    ok=swarm_device_config:policy(Key,ask,#{}),
    ?assertEqual({error,waiting_for_approval},swarm_device_config:request(Key,<<"PEER">>))
end).

%% Whoever is told of a change reads the new consent, never the old one: the
%% audio Worker would otherwise leave an allowed speaker off.
a_change_is_readable_when_it_is_told_test() -> fixture(fun(_) ->
    Test=self(),Tag=make_ref(),{ok,Groups}=pg:start_link(swarm_published_state),
    Reader=spawn_link(fun() ->
        ok=pg:join(swarm_published_state,{some_session,audio_changed},self()),Test ! {Tag,ready},
        (fun Loop() -> receive {published_state,_,audio_changed,_} ->
            Test ! {Tag,maps:get(speaker,ba_audio_controls:consent())},Loop() end end)()
    end),
    Told=fun() -> receive {Tag,Value} -> Value after 1000 -> nothing end end,
    try
        ready=Told(),
        [begin
            ok=swarm_device_config:change(#{speaker => On},#{}),
            ?assertEqual(On,Told())
         end || _ <- lists:seq(1,100),On <- [true,false]]
    after unlink(Reader),exit(Reader,kill),gen_server:stop(Groups) end
end).

%% Pressing the speaker or mic button takes it over (owner 2026-11-30): its
%% choice becomes Ask and stays Ask while it plays; turning it on is consent.
%% Always from Settings hands it back.
a_button_press_takes_the_resource_over_test() -> fixture(fun(_) ->
    Policy=fun(K) -> maps:get(K,maps:get(policies,swarm_device_config:snapshot())) end,
    ok=swarm_device_config:policy(speaker,always,#{}),
    ?assertEqual(always,Policy(speaker)),
    ok=swarm_device_config:take_control(speaker,true),
    ?assertEqual(ask,Policy(speaker)),
    ?assert(maps:get(speaker,ba_audio_controls:consent())),
    ok=swarm_device_config:take_control(speaker,false),
    ?assertEqual(ask,Policy(speaker)),
    ok=swarm_device_config:policy(speaker,always,#{}),
    ?assertEqual(always,Policy(speaker)),
    %% The mic: off and no consent; turning it on consents, and it is Ask.
    ok=swarm_device_config:policy(microphone,no,#{}),
    ok=swarm_device_config:take_control(microphone,true),
    ?assertEqual(ask,Policy(microphone)),
    ?assert(maps:get(microphone,ba_audio_controls:consent()))
end).

playback_approval_asks_once_per_device_test() -> fixture(fun(_) ->
    Key=playback_control,Peer= <<"PEER">>,Other= <<"OTHER">>,Id= <<"ACTION">>,
    Pending=#{id => Id,direction => next,deadline => erlang:monotonic_time(millisecond)+30000},
    %% Approve for me covers playback requests too.
    ok=swarm_device_config:auto_accept(true,#{}),
    ?assertEqual(ok,swarm_requests:approve(Key,Peer,Pending)),
    ok=swarm_device_config:auto_accept(false,#{}),
    ?assertEqual(ask,swarm_device_config:policy(Key)),
    ?assertEqual({error,waiting_for_approval},swarm_requests:approve(Key,Peer,Pending)),
    ?assertMatch([#{id := Id,key := Key,from := Peer,direction := <<"next">>}],
        maps:get(requests,swarm_device_config:snapshot())),
    %% A declined request is consumed; the Device is asked again next time.
    ?assertMatch({ok,#{id := Id}},swarm_device_config:answer_action(Key,Id,false)),
    ?assertEqual({error,request_expired},swarm_device_config:answer_action(Key,Id,true)),
    ?assertEqual({error,waiting_for_approval},swarm_requests:approve(Key,Peer,Pending)),
    %% Approved once: that Device's later requests go through; others still ask.
    ?assertMatch({ok,#{id := Id}},swarm_device_config:answer_action(Key,Id,true)),
    ?assertEqual(ok,swarm_requests:approve(Key,Peer,Pending#{id => <<"NEXT">>})),
    ?assertEqual({error,waiting_for_approval},swarm_requests:approve(Key,Other,Pending#{id => <<"THIRD">>})),
    %% A new choice starts over.
    ok=swarm_device_config:policy(Key,no,#{}),
    ?assertEqual({error,refused},swarm_requests:approve(Key,Peer,Pending)),
    ok=swarm_device_config:policy(Key,ask,#{}),
    ?assertEqual({error,waiting_for_approval},swarm_requests:approve(Key,Peer,Pending#{id => <<"FOURTH">>})),
    ok=swarm_device_config:policy(Key,always,#{}),
    ?assertEqual(ok,swarm_requests:approve(Key,Peer,Pending))
end).

shared_approval_pipeline_test() -> fixture(fun(_) ->
    Keys=[speaker,on_air_requests,rights_requests],
    ok=swarm_device_config:auto_accept(false,#{}),
    ok=swarm_device_config:auto_grant(false,#{}),
    [begin
        ok=swarm_device_config:policy(K,ask,#{}),
        ?assertEqual({error,waiting_for_approval},swarm_requests:approve(K,<<"PEER">>)),
        ok=swarm_device_config:policy(K,always,#{}),
        ?assertEqual(ok,swarm_requests:approve(K,<<"PEER">>)),
        ok=swarm_device_config:policy(K,no,#{}),
        ?assertEqual({error,refused},swarm_requests:approve(K,<<"PEER">>))
    end || K <- Keys],
    ok=swarm_device_config:auto_grant(true,#{}),
    ?assertEqual(ok,swarm_requests:approve(on_air_requests,<<"PEER">>)),
    ?assertEqual(ok,swarm_requests:approve(rights_requests,<<"PEER">>)),
    ?assertEqual({error,refused},swarm_requests:approve(speaker,<<"PEER">>)),
    ok=swarm_device_config:auto_grant(false,#{}),
    ok=swarm_device_config:auto_accept(true,#{}),
    ?assertEqual(ok,swarm_requests:approve(speaker,<<"PEER">>)),
    ?assertEqual({error,refused},swarm_requests:approve(on_air_requests,<<"PEER">>)),
    ?assertEqual({error,invalid_configuration},swarm_requests:approve(unknown,<<"PEER">>))
end).

restart_keeps_settings_not_history_test() -> fixture(fun(_) ->
    ok=ba_audio_controls:capability(microphone,true),
    ?assertEqual(<<"Enable microphone">>,maps:get(undo_label,swarm_device_config:snapshot())),
    restart(),
    %% The Device starts from its settings; undo history lives only while it runs.
    ?assert(maps:get(microphone,ba_audio_controls:consent())),
    ?assertNot(maps:get(can_undo,swarm_device_config:snapshot())),
    ok=swarm_settings:flush(),gen_server:stop(swarm_device_config),gen_server:stop(swarm_settings),
    {ok,_}=swarm_settings:start_link(),{ok,_}=swarm_device_config:start_link(),
    ?assert(maps:get(microphone,ba_audio_controls:consent()))
end).

inspect_ask_and_no_survive_a_restart_test() -> fixture(fun(_) ->
    [begin
        ok=swarm_device_config:policy(inspect,Choice,#{}),
        ok=swarm_settings:flush(),gen_server:stop(swarm_device_config),gen_server:stop(swarm_settings),
        {ok,_}=swarm_settings:start_link(),{ok,_}=swarm_device_config:start_link(),
        ?assertEqual(Choice,swarm_device_config:policy(inspect)),
        ?assertNot(maps:get(inspect,swarm_device_config:consent()))
    end || Choice <- [ask,no]]
end).

no_ops_and_errors_do_not_add_edits_test() -> fixture(fun(_) ->
    Before=swarm_device_config:snapshot(),
    ok=swarm_device_config:change(#{microphone => false},#{}),
    ?assertEqual({error,invalid_configuration},swarm_device_config:change(#{microphone => yes},#{})),
    ?assertEqual({error,invalid_configuration},swarm_device_config:change(#{new_setting => true},#{})),
    ?assertEqual(Before,swarm_device_config:snapshot()),
    ?assertEqual({error,nothing_to_undo},swarm_device_config:undo(#{})),
    ?assertEqual({error,nothing_to_redo},swarm_device_config:redo(#{}))
end).

new_edit_after_undo_discards_redo_test() -> fixture(fun(_) ->
    ok=swarm_device_config:change(#{microphone => true},#{}),
    ok=swarm_device_config:change(#{speaker => false},#{}),
    ok=swarm_device_config:undo(#{}),
    ok=swarm_device_config:change(#{broadcast => true},#{}),
    ?assertNot(maps:get(can_redo,swarm_device_config:snapshot())),
    ?assertEqual({error,nothing_to_redo},swarm_device_config:redo(#{}))
end).

revision_and_retry_protect_multi_client_undo_test() -> fixture(fun(_) ->
    ok=swarm_device_config:change(#{speaker => true},#{}),
    ok=swarm_device_config:change(#{microphone => true},#{}),
    ok=swarm_device_config:change(#{speaker => false},#{}),
    R=maps:get(revision,swarm_device_config:snapshot()),
    ?assertEqual({error,configuration_changed},swarm_device_config:undo(#{expected_revision => R-1})),
    Options=#{expected_revision => R,request_id => <<"undo-once">>},
    ?assertEqual({error,local_approval_required},swarm_device_config:undo(Options)),
    ?assertEqual(R,maps:get(revision,swarm_device_config:snapshot())),
    ?assert(maps:get(microphone,swarm_device_config:consent())),
    ?assertNot(maps:get(speaker,swarm_device_config:consent()))
end).

history_is_bounded_test() -> fixture(fun(_) ->
    [ok=swarm_device_config:change(#{broadcast => N rem 2=:=1},#{}) || N <- lists:seq(1,120)],
    ?assertEqual(101,length(maps:get(entries,swarm_device_config:snapshot()))),
    [ok=swarm_device_config:undo(#{}) || _ <- lists:seq(1,100)],
    ?assertEqual({error,nothing_to_undo},swarm_device_config:undo(#{})),
    ?assert(maps:get(can_redo,swarm_device_config:snapshot()))
end).

internal_setter_and_bridge_share_one_owner_test() -> fixture(fun(_) ->
    Parent=self(),spawn(fun() -> Parent ! {done,ba_audio_controls:capability(microphone,true)} end),
    receive {done,ok} -> ok after 1000 -> error(no_internal_change) end,
    ?assertEqual(1,maps:get(revision,swarm_device_config:snapshot())),
    ok=swarm_device_config:change(#{microphone => false},#{}),
    ?assertEqual(2,maps:get(revision,swarm_device_config:snapshot())),
    ?assertNot(maps:get(microphone,ba_audio_controls:consent()))
end).

restart() -> gen_server:stop(swarm_device_config),{ok,_}=swarm_device_config:start_link(),ok.
fixture(F) ->
    Env=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    Keys=[audio_automation,audio_capture_sources],
    Old=[{K,application:get_env(ba_device,K)} || K <- Keys],
    Dir=filename:join("/tmp","ba-config-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$A)),
    {ok,Graph}=swarm_local_graph:start_link(),
    {ok,_}=swarm_settings:start_link(),{ok,_}=swarm_device_config:start_link(),
    try F(Dir) after
        gen_server:stop(swarm_device_config),gen_server:stop(swarm_settings),unlink(Graph),exit(Graph,shutdown),file:del_dir_r(Dir),
        [case V of false -> os:unsetenv(K);_ -> os:putenv(K,V) end || {K,V} <- Env],
        [case V of undefined -> application:unset_env(ba_device,K);{ok,X} -> application:set_env(ba_device,K,X) end || {K,V} <- Old]
    end.

playback_wire_choices_test() ->
    Step=#{<<"kind">> => <<"playback_step">>,<<"incarnation">> => binary:copy(<<"A">>,32)},
    [ok=ba_playback_control:validate(Step#{<<"direction">> => D})
        || D <- [<<"previous">>,<<"next">>,<<"playpause">>]],
    ?assertError(function_clause,ba_playback_control:validate(Step#{<<"direction">> => <<"other">>})),
    Result=#{<<"kind">> => <<"playback_result">>,<<"status">> => <<"done">>,<<"track">> => <<"Track">>},
    ok=ba_playback_control:validate(Result),
    ?assertError({badmatch,busy},ba_playback_control:validate(Result#{<<"status">> => <<"busy">>})).

calibration_role_test() -> fixture(fun(_) ->
    ok=swarm_device_config:auto_accept(false,#{}),
    ok=swarm_device_config:policy(calibration,always,#{}),
    ok=swarm_device_config:policy(microphone,ask,#{}),
    ?assertEqual(measure,swarm_device_config:calibration_role()),
    ok=swarm_device_config:policy(microphone,no,#{}),
    ?assertEqual(speaker,swarm_device_config:calibration_role()),
    ok=swarm_device_config:policy(calibration,no,#{}),
    ?assertEqual(skip,swarm_device_config:calibration_role()),
    ok=swarm_device_config:auto_accept(true,#{}),
    ?assertEqual(skip,swarm_device_config:calibration_role())
end).
