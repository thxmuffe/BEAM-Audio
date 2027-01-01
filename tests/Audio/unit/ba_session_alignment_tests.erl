-module(ba_session_alignment_tests).
-include_lib("eunit/include/eunit.hrl").

%% A calibration problem is critical only without a delay for the output playing.
problem_level_test() -> in_directory(fun(_) ->
    swarm_session_scope:run(<<"tab1">>,fun() ->
        _=swarm_published_state:open(ba_session_alignment),
        Level=fun(Outputs) ->
            ok=swarm_published_state:publish(ba_session_alignment,#{outputs => Outputs}),
            ba_session_alignment:problem_level()
        end,
        ?assertEqual(error,Level([])),
        ?assertEqual(error,Level([#{playing => false}])),
        ?assertEqual(debug,Level([#{playing => true}]))
    end)
end).

%% Delays saved by older builds move once to the Device's own settings file.
moved_test() -> in_directory(fun(Dir) ->
    A=binary:copy(<<"A">>,32),B=binary:copy(<<"B">>,32),
    Self=binary:copy(<<"1">>,64),Peer=binary:copy(<<"2">>,64),
    swarm_session_scope:run(<<"tab1">>,fun() ->
        %% Builds until 2026-12-25 kept the delay among a round's results.
        ok=swarm_session_scope:run(A,fun() ->
            swarm_device_store:save(session_audio,#{session => A,device => Self,alignment => 7.5,alignment_round => B})
        end),
        [begin
             Again=delay(<<"tab1">>,A,Self),
             ?assertMatch(#{alignment_ms := 7.5,round := B},ba_session_alignment:settings()),
             ok=gen_server:stop(Again)
         end || _ <- [moved,saved_by_itself]],
        %% Another identity does not take over a file from then.
        ok=swarm_settings:put(output_delays,#{}),
        Other=delay(<<"tab1">>,A,Peer),
        ?assertMatch(#{alignment_ms := 0},ba_session_alignment:settings()),
        ok=gen_server:stop(Other),
        %% Until 2026-12-28 the delays were in the Session's own file.
        Saved=#{session => A,device => Self,output => <<"bt">>,outputs => #{<<"bt">> => #{name => <<"JBL">>,ms => 42.0,round => B}}},
        ok=swarm_session_scope:run(A,fun() -> swarm_device_store:save(session_alignment,Saved) end),
        [begin
             Again=delay(<<"tab1">>,A,Self),
             ?assertMatch(#{alignment_ms := 42.0,round := B},ba_session_alignment:settings()),
             ok=gen_server:stop(Again),
             ?assertMatch(#{A := #{outputs := #{<<"bt">> := #{ms := 42.0}}}},swarm_settings:get(output_delays,#{}))
         end || _ <- [moved,settings]]
    end),
    swarm_session_scope:run(A,fun() -> swarm_device_store:forget_session(A) end),
    ?assertNot(filelib:is_file(filename:join([Dir,"sessions",A,"session_alignment.term"]))),
    ?assertEqual(#{},swarm_settings:get(output_delays,none)),
    %% Ten rounds of a speaker are kept; a round that reports again counts once.
    [ba_speaker_history:add([{<<"x">>,<<"X">>,N*1.0}],A,<<N>>,N) || N <- lists:seq(1,12)],
    ok=ba_speaker_history:add([{<<"x">>,<<"X">>,99.0}],A,<<12>>,13),
    ?assertEqual([99.0|[N*1.0 || N <- lists:seq(11,3,-1)]],[Ms || #{ms := Ms} <- ba_speaker_history:values(<<"x">>)])
end).

in_directory(F) ->
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-profile-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Old=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED","test"),
    {ok,_}=swarm_settings:start_link(),{ok,Graph}=swarm_local_graph:start_link(),
    {ok,Pub}=pg:start_link(swarm_published_state),
    ok=swarm_session_scope:init(),
    try F(Dir)
    after
        ets:delete(swarm_session_registry),
        [gen_server:stop(Pid) || Pid <- [Pub,Graph,swarm_settings]],
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K,V) end || {K,V} <- Old],
        file:del_dir_r(Dir)
    end.

%% The process that holds the delay, in a tab of the Session.
delay(Tab,Session,Self) ->
    ok=swarm_session_scope:enter(Tab),
    _=swarm_published_state:open(swarm_membership_state),
    ok=swarm_published_state:publish(swarm_membership_state,#{status => #{session => Session,id => Self}}),
    {ok,Pid}=ba_session_alignment:start_link(),
    Pid.
