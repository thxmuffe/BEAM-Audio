-module(ba_session_audio_tests).
-include_lib("eunit/include/eunit.hrl").

%% Who a finished round leaves with an older correction, or none.
unmeasured_test() ->
    Profile=#{measurement => #{round => <<"r">>,pairs => [#{output_device => D} || D <- [<<"a">>,<<"b">>,<<"c">>]]}},
    S=#{audio_profile => Profile,calibration_peers => [{<<"r">>,#{<<"b">> => failed,<<"c">> => [],<<"phone">> => failed}}]},
    ?assertEqual([<<"b">>,<<"late">>,<<"phone">>],ba_session_audio:unmeasured([<<"a">>,<<"c">>,<<"late">>],S)),
    ?assertEqual([],ba_session_audio:unmeasured([<<"a">>],S#{calibration_peers := []})).

%% A round counts the channels of all outputs in one row; a list shows them by output.
own_loudness_test() ->
    ?assertEqual([],ba_session_audio:own_loudness(#{audio_profile => #{}})).

%% A partial round sets the timing but keeps the places of Devices still here.
partial_round_keeps_the_map_test() ->
    Round=fun(R,Heard) -> #{measurement => #{round => R,device => <<"me">>,pairs => []},heard => maps:from_list([{D,H} || {D,H} <- Heard])} end,
    At=[[1,1000,40]],Full=Round(<<"full">>,[{<<"a">>,At},{<<"b">>,At}]),
    Next=fun(Here,Heard) -> ba_session_audio:remap(Here,(Round(<<"next">>,Heard))#{map => Full,position => [1,2,3]}) end,
    Kept=Next([<<"a">>,<<"b">>],[{<<"a">>,At},{<<"b">>,failed}]),
    ?assertMatch(#{map := Full,position := [1,2,3],measurement := #{round := <<"next">>}},Kept),
    ?assertMatch({#{round := <<"full">>},#{<<"full">> := _}},ba_session_audio:map_result(#{audio_profile => Kept})),
    %% The rest of its reports arrive, or the missing Device has left: the new round is the map.
    [begin
         ?assertMatch(#{map := #{measurement := #{round := <<"next">>}}},P),
         ?assertNot(maps:is_key(position,P)),
         ?assertEqual(null,ba_session_audio:map_result(#{audio_profile => P}))
     end || P <- [Next([<<"a">>,<<"b">>],[{<<"a">>,At},{<<"b">>,At}]),Next([<<"a">>],[{<<"a">>,At}])]].

%% One round gives each output its delay; a switch applies the one that plays.
output_switch_test() -> in_directory(fun(Dir) ->
    A=binary:copy(<<"A">>,32),Self=binary:copy(<<"1">>,64),
    Pair=fun(N,Ch) -> #{slot => N,output_device => Self,output_channel => Ch,detected => true} end,
    Round=#{device => Self,measurement => #{round => A,clock_ms => 1.0,pairs => [Pair(1,1),Pair(2,2),Pair(4,3),Pair(5,4)],
        <<"outputs">> => [#{<<"name">> => <<"JBL">>,<<"channels">> => 2,<<"id">> => <<"bt">>},
                          #{<<"name">> => <<"Mac">>,<<"channels">> => 2,<<"id">> => <<"mac">>}]}},
    Playing=fun(Id,Name) ->
        ok=ba_session_alignment:output(Id,Name),
        _=sys:get_state(global:whereis_name({ba_session,node(),<<"tab1">>,ba_session_alignment})),
        #{ms := Ms}=ba_session_alignment:settings(),Ms
    end,
    ba_session_scope:run(<<"tab1">>,fun() ->
        Delay=delay(<<"tab1">>,A,Self),
        {global,Chat}=ba_session_scope:name(<<"tab1">>,ba_chat),
        yes=global:register_name(Chat,self()),
        try
            ?assertEqual(0,Playing(<<"bt">>,<<"JBL">>)),
            _=ba_session_audio:corrected(A,#{Self => 201.0,4 => 11.0,5 => 99.0},Round),
            ?assertMatch(#{ms := 200.0,round := A},ba_session_alignment:settings()),
            ?assertEqual(10.0,Playing(<<"mac">>,<<"Mac">>)),
            receive {'$gen_cast',{notice,_,_,_,_}} -> error(calibrated_output_noticed) after 0 -> ok end,
            %% One that no round measured plays with what the OS reports, and Chat says so.
            ?assertEqual(0,Playing(<<"jack">>,<<"Headphones">>)),
            receive {'$gen_cast',{notice,calibration,Self,<<"is now playing on Headphones",_/binary>>,info}} -> ok after 0 -> error(no_notice) end,
            ?assertEqual(200.0,Playing(<<"bt">>,<<"JBL">>)),
            %% A round without the Bluetooth speaker leaves its delay.
            _=ba_session_audio:corrected(A,#{4 => 21.0},Round),
            ?assertEqual(20.0,Playing(<<"mac">>,<<"Mac">>)),
            %% A round that only measures is remembered, and applied when it is released.
            #{measurement := M0}=Round,
            Held=Round#{session => A,measurement := M0#{<<"apply">> => false}},
            ?assert(ba_session_audio:held(Held)),
            _=ba_session_audio:corrected(A,#{4 => 31.0},Held),
            ?assertEqual(20.0,Playing(<<"mac">>,<<"Mac">>)),
            ?assertEqual(30.0,ba_speaker_history:measured(<<"mac">>,A)),
            ?assertEqual(null,ba_speaker_history:measured(<<"mac">>,<<"other">>)),
            Released=ba_session_audio:release(Held),
            ?assertNot(ba_session_audio:held(Released)),
            _=ba_session_audio:corrected(A,#{4 => 31.0},Released),
            ?assertEqual(30.0,Playing(<<"mac">>,<<"Mac">>)),
            _=ba_session_audio:corrected(A,#{4 => 21.0},Round),
            ok=gen_server:stop(Delay),
            %% Both delays are in the Device's own settings file, by Session and output.
            ok=ba_settings:flush(),
            {ok,Terms}=file:consult(filename:join(Dir,"user.device.config")),
            ?assertMatch(#{A := #{output := <<"mac">>,outputs := #{<<"bt">> := #{ms := 200.0},<<"mac">> := #{ms := 20.0}}}},
                         proplists:get_value(output_delays,Terms)),
            ok=gen_server:stop(ba_settings),{ok,_}=ba_settings:start_link(),
            Again=delay(<<"tab1">>,A,Self),
            ?assertMatch(#{ms := 20.0},ba_session_alignment:settings()),
            ?assertEqual(200.0,Playing(<<"bt">>,<<"JBL">>)),
            ok=gen_server:stop(Again)
        after global:unregister_name(Chat) end
    end)
end).

profile_test() -> in_directory(fun(Dir) ->
    A=binary:copy(<<"A">>,32),B=binary:copy(<<"B">>,32),
    Self=binary:copy(<<"1">>,64),Peer=binary:copy(<<"2">>,64),
        ok=ba_settings:put(output_correction_round,A),
        ok=ba_settings:put(output_correction_ms,99),
        ?assertEqual(0,ba_audio_engine:output_correction_ms()),
        ok=ba_audio_engine:set_output_correction(5),
        Pair=fun(N,D,Ms) -> #{slot => N,output_device => D,output_channel => 1,
            detected => true,arrival_ms => Ms,ir_snr_db => 42,onboard => true} end,
        Result=#{device => Self,round => A,pairs => [Pair(1,Self,30),Pair(2,Peer,20)]},
        P=ba_session_scope:run(<<"tab1">>,fun() ->
            Delay=delay(<<"tab1">>,A,Self),
            P0=ba_session_audio:measured(Result,[{A,#{Peer => [[1,40000,42],[2,10000,42]]}}],ba_session_audio:load(A,Self)),
            %% Without a calibration provider the round is only measured.
            {A,#{peers := [#{device := Peer}]}=Round}=ba_session_audio:unsolved(P0),
            Request=ba_calibration_provider:request(Round),
            Missing=receive M -> ba_calibration_provider:answer(M,Request) end,
            _=ba_session_audio:corrected(A,Missing,P0),
            ?assertEqual(5,ba_audio_payload:output_correction_ms()),
            %% An answer about another round, or one out of bounds, changes nothing.
            _=ba_session_audio:corrected(B,#{Self => 10.0},P0),
            _=ba_session_audio:corrected(A,#{Self => 501},P0),
            ?assertEqual(5,ba_audio_payload:output_correction_ms()),
            _=ba_session_audio:corrected(A,#{Self => 10.0},P0),
            ?assertEqual(10.0,ba_audio_payload:output_correction_ms()),
            ?assertEqual(P0,ba_session_audio:peer(B,Peer,[],P0)),
            %% This Device's clock is 18 ms ahead of the sender's: not a late speaker.
            #{measurement := Measured}=P0,
            _=ba_session_audio:corrected(A,#{Self => 10.0},P0#{measurement := Measured#{clock_ms => -18}}),
            ?assertMatch(#{alignment_ms := 23.0,ms := 28.0},ba_session_alignment:settings()),
            _=ba_session_audio:corrected(A,#{Self => 10.0},P0),
            ?assertMatch({error,_},ba_session_audio:configure(#{<<"round">> => B},P0)),
            {ok,P1}=ba_session_audio:configure(#{<<"round">> => A,<<"role">> => <<"rear_left">>,
                <<"position">> => [-2,1,-3]},P0),
            ok=gen_server:stop(Delay),
            P1
        end),
        ?assertEqual(5,ba_audio_engine:output_correction_ms()),
        ?assertEqual(5,ba_session_scope:run(B,fun ba_audio_payload:output_correction_ms/0)),
        ba_session_scope:run(<<"tab2">>,fun() ->
            Delay=delay(<<"tab2">>,A,Self),
            ?assertEqual(P,ba_session_audio:open()),
            ?assertMatch(#{hardware_ms := 5,alignment_ms := 5.0,ms := 10.0,round := A},ba_session_alignment:settings()),
            New=ba_session_audio:measured(Result#{round := B},[],P),
            ?assertEqual(<<"rear_left">>,maps:get(role,New)),
            ?assertNot(maps:is_key(position,New)),
            %% The new round heard nobody else, so the earlier correction stays.
            ?assertEqual(none,ba_session_audio:unsolved(New)),
            ?assertMatch(#{ms := 10.0,round := A},ba_session_alignment:settings()),
            ok=gen_server:stop(Delay),
            %% Builds until 2026-12-25 kept the delay among a round's results.
            ok=ba_session_scope:run(A,fun() ->
                ba_device_store:save(session_audio,P#{alignment => 7.5,alignment_round => B})
            end),
            ok=ba_settings:put(output_delays,#{}),
            [begin
                 Again=delay(<<"tab2">>,A,Self),
                 ?assertMatch(#{alignment_ms := 7.5,round := B},ba_session_alignment:settings()),
                 ok=gen_server:stop(Again)
             end || _ <- [moved,saved_by_itself]],
            ?assertEqual(P,ba_session_audio:load(A,Self)),
            %% Another identity does not take over a file from then.
            ok=ba_settings:put(output_delays,#{}),
            Other=delay(<<"tab2">>,A,Peer),
            ?assertMatch(#{alignment_ms := 0},ba_session_alignment:settings()),
            ok=gen_server:stop(Other),
            %% Until 2026-12-28 the delays were in the Session's own file. They move once.
            Saved=#{session => A,device => Self,output => <<"bt">>,outputs => #{<<"bt">> => #{name => <<"JBL">>,ms => 42.0,round => B}}},
            ok=ba_session_scope:run(A,fun() -> ba_device_store:save(session_alignment,Saved) end),
            [begin
                 Again=delay(<<"tab2">>,A,Self),
                 ?assertMatch(#{alignment_ms := 42.0,round := B},ba_session_alignment:settings()),
                 ok=gen_server:stop(Again),
                 ?assertMatch(#{A := #{outputs := #{<<"bt">> := #{ms := 42.0}}}},ba_settings:get(output_delays,#{}))
             end || _ <- [moved,settings]]
        end),
        ?assertEqual(#{session => B,device => Self},ba_session_audio:load(B,Self)),
        ?assertEqual(#{session => A,device => Peer},ba_session_audio:load(A,Peer)),
        Message=ba_session_audio:announcement(P),
        ?assertEqual(ok,check(<<"spatial">>,Message)),
        ?assertEqual([[1,30000,42],[2,20000,42]],ba_calibration_records:arrivals(Message)),
        Loud=ba_session_audio:loudness_announcement(#{measurement => Result#{volumes => [50,null],pairs =>
            [(Pair(1,Self,30))#{level_db => -12.34},(Pair(2,Peer,20))#{level_db => 5.0,input_channel => 2}]}}),
        ?assertEqual(ok,check(<<"loudness">>,Loud)),
        ?assertEqual(#{<<"round">> => A,<<"levels">> => <<1:8,-123:16/signed>>,<<"volumes">> => <<50,255>>},Loud),
        ?assertMatch(#{<<"role">> := <<"rear_left">>,<<"position">> := [-2,1,-3]},Message),
        ba_session_scope:run(A,fun() ->
            T=ba_session_scope:new_table(ba_gossip,[set,protected]),
            Publish=fun(Round) ->
                ets:insert(T,{{Peer,Peer,<<"spatial">>},#{subject => Peer,revision => erlang:system_time(millisecond),
                    value => Message#{<<"round">> := Round}}}),
                ba_session_audio:result(#{audio_profile => P})
            end,
            {#{placements := Both},#{A := Heard}}=Publish(A),
            ?assert(maps:is_key(Peer,Both)),
            ?assert(maps:is_key(Peer,Heard)),
            %% Peer's own record moved to another round: what it said in this one is saved.
            {#{placements := Mine},#{A := OtherRound}}=Publish(B),
            ?assertNot(maps:is_key(Peer,Mine)),
            ?assertEqual([[1,40000,42],[2,10000,42]],maps:get(Peer,OtherRound)),
            ets:delete(T),
            ba_device_store:forget_session(A)
        end),
        ?assertEqual(#{session => A,device => Self},ba_session_audio:load(A,Self)),
        ?assertNot(filelib:is_file(filename:join([Dir,"sessions",A,"session_alignment.term"]))),
        ?assertEqual(#{},ba_settings:get(output_delays,none)),
        %% Ten rounds of a speaker are kept; a round that reports again counts once.
        ok=ba_settings:put(speaker_history,#{}),
        [ba_speaker_history:add([{<<"x">>,<<"X">>,N*1.0}],A,<<N>>,N) || N <- lists:seq(1,12)],
        ok=ba_speaker_history:add([{<<"x">>,<<"X">>,99.0}],A,<<12>>,13),
        ?assertEqual([99.0|[N*1.0 || N <- lists:seq(11,3,-1)]],[Ms || #{ms := Ms} <- ba_speaker_history:values(<<"x">>)])
end).

in_directory(F) ->
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-profile-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Old=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED","test"),
    {ok,_}=ba_settings:start_link(),{ok,Graph}=ba_local_graph:start_link(),
    {ok,Pub}=pg:start_link(ba_published_state),
    ok=ba_session_scope:init(),
    try F(Dir)
    after
        ets:delete(ba_session_registry),
        [gen_server:stop(Pid) || Pid <- [Pub,Graph,ba_settings]],
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K,V) end || {K,V} <- Old],
        file:del_dir_r(Dir)
    end.

check(Topic,Value) ->
    {_,_,_,Check}=ba_calibration_records:gossip_topic(Topic),
    Check(Value).

%% The process that holds the delay, in a tab of the Session.
delay(Tab,Session,Self) ->
    ok=ba_session_scope:enter(Tab),
    _=ba_published_state:open(ba_membership_state),
    ok=ba_published_state:publish(ba_membership_state,#{status => #{session => Session,id => Self}}),
    {ok,Pid}=ba_session_alignment:start_link(),
    Pid.
