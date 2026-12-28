-module(ba_audio_worker_tests).
-include_lib("eunit/include/eunit.hrl").

%% A waiting worker initializes once and sleeps until its input changes.
only_reconciles_on_input_test() ->
    {ok,Graph}=swarm_local_graph:start_link(),
    ok=swarm_published_state:open(swarm_membership_state),
    ok=swarm_published_state:publish(swarm_membership_state,#{audio => {false,unavailable}}),
    try
        {ok,Worker}=ba_audio_worker:start_link(self()),
        try
            reconciled(Worker),idle(Worker),
            ba_audio_worker:input_changed(Worker),
            reconciled(Worker),idle(Worker)
        after gen_server:stop(Worker) end
    after gen_server:stop(Graph) end.
reconciled(Worker) ->
    receive {audio_state,Worker,_} -> ok after 1000 -> error(no_audio_state) end.
idle(Worker) -> receive {audio_state,Worker,_} -> error(idle_reconciliation) after 550 -> ok end.

owned_jobs_end_with_worker_test_() ->
    [{atom_to_list(Reason),fun() -> jobs_end(Reason) end} || Reason <- [normal,crash,kill]].
jobs_end(Reason) ->
    Parent=self(),Scope= <<"test-audio-scope">>,
    {Owner,OwnerRef}=spawn_monitor(fun() ->
        process_flag(trap_exit,true),
        swarm_session_scope:run(Scope,fun() ->
            Work=fun() -> Parent ! {started,self(),swarm_session_scope:current()},receive never -> ok end end,
            {Action,ARef}=ba_audio_worker:start_job(Work),
            {Confirm,CRef}=ba_audio_worker:start_job(Work),
            S=#{actions => #{speaker => #{pid => Action,monitor => ARef}},
                confirmations => #{CRef => #{pid => Confirm}}},
            Parent ! {jobs,self(),Action,Confirm},
            receive
                normal -> ba_audio_worker:terminate(normal,S);
                crash -> exit(test_audio_worker_crash)
            end
        end)
    end),
    receive {jobs,Owner,Action,Confirm} ->
        [receive {started,Pid,Scope} -> ok after 1000 -> error(no_scoped_job) end || Pid <- [Action,Confirm]],
        Refs=[{Pid,monitor(process,Pid)} || Pid <- [Action,Confirm]],
        case Reason of kill -> exit(Owner,kill);_ -> Owner ! Reason end,
        receive {'DOWN',OwnerRef,process,Owner,_} -> ok after 1000 -> error(worker_survived) end,
        [receive {'DOWN',Ref,process,Pid,_} -> ok after 1000 -> error(job_survived_worker) end || {Pid,Ref} <- Refs]
    after 1000 -> exit(Owner,kill),error(no_owned_jobs) end.

mute_result_returns_through_worker_once_test() ->
    Ref=make_ref(),Id= <<"mute">>,Worker=self(),
    S=#{owner => self(),actions => #{},confirmations => #{Ref => #{pid => self(),id => Id,worker => Worker}}},
    {noreply,Next}=ba_audio_worker:handle_info({'DOWN',Ref,process,undefined,{confirmed,completed}},S),
    ?assertEqual(#{},maps:get(confirmations,Next)),
    receive {audio_control_finished,Worker,speaker,Id,completed} -> ok after 1000 -> error(no_completion) end,
    {noreply,Next}=ba_audio_worker:handle_info({'DOWN',Ref,process,undefined,{confirmed,completed}},Next),
    receive {audio_control_finished,_,_,_,_} -> error(duplicate_completion) after 0 -> ok end.

mute_job_failure_is_reported_test() ->
    Ref=make_ref(),Id= <<"mute">>,
    S=#{owner => self(),actions => #{},confirmations => #{Ref => #{pid => self(),id => Id,worker => self()}}},
    {noreply,_}=ba_audio_worker:handle_info({'DOWN',Ref,process,undefined,killed},S),
    receive {audio_control_finished,_,speaker,Id,{failed,audio_control_failed}} -> ok
    after 1000 -> error(no_failure) end.

observer_shutdown_joins_diagnostic_job_test() ->
    Parent=self(),
    {Owner,OwnerRef}=spawn_monitor(fun() ->
        process_flag(trap_exit,true),
        {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() -> receive never -> ok end end),
        Parent ! {diagnostic_job,self(),Pid},
        receive stop -> ba_audio_observer:terminate(normal,#{diagnostic_request => {Pid,Ref}}) end
    end),
    receive {diagnostic_job,Owner,Job} ->
        JobRef=monitor(process,Job),Owner ! stop,
        receive {'DOWN',OwnerRef,process,Owner,normal} -> ok after 1000 -> error(observer_survived) end,
        ?assertNot(is_process_alive(Job)),
        receive {'DOWN',JobRef,process,Job,killed} -> ok after 1000 -> error(diagnostic_survived) end
    after 1000 -> exit(Owner,kill),error(no_diagnostic_job) end.

observer_consumes_only_current_diagnostic_result_test() ->
    Ref=make_ref(),S=#{owner => self(),diagnostic_request => {self(),Ref}},
    {noreply,Next}=ba_audio_observer:handle_info({'DOWN',Ref,process,undefined,{diagnostics,#{},[],123}},S),
    ?assertEqual(false,maps:is_key(diagnostic_request,Next)),
    ?assertEqual({#{},[],123},maps:get(diagnostic_snapshot,Next)),
    ?assertEqual({noreply,Next},ba_audio_observer:handle_info({'DOWN',Ref,process,undefined,{diagnostics,#{},[],456}},Next)).

pending_stop_prevents_capture_restart_test() ->
    S=#{actions => #{broadcast => #{desired => false}}},
    ?assertNot(ba_audio_worker:capture_allowed(broadcast,true,S)),
    ?assert(ba_audio_worker:capture_allowed(microphone,true,S)),
    ?assert(ba_audio_worker:capture_allowed(broadcast,true,#{actions => #{}})),
    ?assertNot(ba_audio_worker:capture_allowed(broadcast,false,#{actions => #{}})).
