-module(ba_session_audio_tests).
-include_lib("eunit/include/eunit.hrl").

%% Who a finished round leaves with an older correction, or none.
unmeasured_test() ->
    Profile=#{measurement => #{round => <<"r">>,pairs => [#{output_device => D} || D <- [<<"a">>,<<"b">>,<<"c">>]]}},
    S=#{audio_profile => Profile,calibration_peers => [{<<"r">>,#{<<"b">> => failed,<<"c">> => [],<<"phone">> => failed}}]},
    ?assertEqual([<<"b">>,<<"late">>,<<"phone">>],ba_session_audio:unmeasured([<<"a">>,<<"c">>,<<"late">>],S)),
    ?assertEqual([],ba_session_audio:unmeasured([<<"a">>],S#{calibration_peers := []})).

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

profile_test() ->
    A=binary:copy(<<"A">>,32),B=binary:copy(<<"B">>,32),
    Self=binary:copy(<<"1">>,64),Peer=binary:copy(<<"2">>,64),
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-profile-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Old=[{K,os:getenv(K)} || K <- ["BA_STATE_DIR","BA_IDENTITY_SEED"]],
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),os:putenv("BA_IDENTITY_SEED","test"),
    {ok,_}=ba_settings:start_link(),{ok,Graph}=ba_local_graph:start_link(),
    {ok,Pub}=pg:start_link(ba_published_state),
    ok=ba_session_scope:init(),
    try
        ok=ba_settings:put(output_correction_round,A),
        ok=ba_settings:put(output_correction_ms,99),
        ?assertEqual(0,ba_audio_engine:output_correction_ms()),
        ok=ba_audio_engine:set_output_correction(5),
        Pair=fun(N,D,Ms) -> #{slot => N,output_device => D,output_channel => 1,
            detected => true,arrival_ms => Ms,ir_snr_db => 42,onboard => true} end,
        Result=#{device => Self,round => A,pairs => [Pair(1,Self,30),Pair(2,Peer,20)]},
        P=ba_session_scope:run(<<"tab1">>,fun() ->
            _=ba_published_state:open(ba_session_alignment),
            P0=ba_session_audio:measured(Result,[{A,#{Peer => [[1,40000,42],[2,10000,42]]}}],ba_session_audio:load(A,Self)),
            %% Without a calibration provider the round is only measured.
            {A,#{peers := [#{device := Peer}]}=Round}=ba_session_audio:unsolved(P0),
            Request=ba_calibration_provider:request(Round),
            Missing=receive M -> ba_calibration_provider:answer(M,Request) end,
            ?assertEqual(P0,ba_session_audio:corrected(A,Missing,P0)),
            ?assertEqual(5,ba_audio_payload:output_correction_ms()),
            %% An answer about another round, or one out of bounds, changes nothing.
            ?assertEqual(P0,ba_session_audio:corrected(B,#{Self => 10.0},P0)),
            ?assertEqual(P0,ba_session_audio:corrected(A,#{Self => 501},P0)),
            PA=ba_session_audio:corrected(A,#{Self => 10.0},P0),
            ?assertEqual(10.0,ba_audio_payload:output_correction_ms()),
            ?assertEqual(PA,ba_session_audio:peer(B,Peer,[],PA)),
            %% This Device's clock is 18 ms ahead of the sender's: not a late speaker.
            #{measurement := Measured}=P0,
            ?assertMatch(#{alignment := 23.0},ba_session_audio:corrected(A,#{Self => 10.0},P0#{measurement := Measured#{clock_ms => -18}})),
            PA=ba_session_audio:corrected(A,#{Self => 10.0},P0),
            ?assertMatch({error,_},ba_session_audio:configure(#{<<"round">> => B},PA)),
            {ok,P1}=ba_session_audio:configure(#{<<"round">> => A,<<"role">> => <<"rear_left">>,
                <<"position">> => [-2,1,-3]},PA),
            P1
        end),
        ?assertEqual(5,ba_audio_engine:output_correction_ms()),
        ?assertEqual(5,ba_session_scope:run(B,fun ba_audio_payload:output_correction_ms/0)),
        ba_session_scope:run(<<"tab2">>,fun() ->
            _=ba_published_state:open(ba_membership_state),
            ok=ba_published_state:publish(ba_membership_state,#{status => #{session => A,id => Self}}),
            ?assertEqual(P,ba_session_audio:open()),
            ?assertMatch(#{hardware_ms := 5,alignment_ms := 5.0,ms := 10.0,round := A},ba_session_audio:settings()),
            New=ba_session_audio:measured(Result#{round := B},[],P),
            ?assertEqual(<<"rear_left">>,maps:get(role,New)),
            ?assertNot(maps:is_key(position,New)),
            %% The new round heard nobody else, so the earlier correction stays.
            ?assertEqual(none,ba_session_audio:unsolved(New)),
            ?assertMatch(#{ms := 10.0,round := A},ba_session_audio:settings())
        end),
        ?assertEqual(#{session => B,device => Self},ba_session_audio:load(B,Self)),
        ?assertEqual(#{session => A,device => Peer},ba_session_audio:load(A,Peer)),
        Message=ba_session_audio:announcement(P),
        ?assertEqual(ok,ba_session_audio:valid(Message)),
        ?assertEqual([[1,30000,42],[2,20000,42]],ba_session_audio:arrivals(Message)),
        Loud=ba_session_audio:loudness_announcement(#{measurement => Result#{volumes => [50,null],pairs =>
            [(Pair(1,Self,30))#{level_db => -12.34},(Pair(2,Peer,20))#{level_db => 5.0,input_channel => 2}]}}),
        ?assertEqual(ok,ba_session_audio:valid_loudness(Loud)),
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
        ?assertEqual(#{session => A,device => Self},ba_session_audio:load(A,Self))
    after
        ets:delete(ba_session_registry),
        [gen_server:stop(Pid) || Pid <- [Pub,Graph,ba_settings]],
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K,V) end || {K,V} <- Old],
        file:del_dir_r(Dir)
    end.
