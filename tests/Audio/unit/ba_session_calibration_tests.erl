-module(ba_session_calibration_tests).
-include_lib("eunit/include/eunit.hrl").

%% A round that times out names the neighbours that never answered.
unanswered_test() ->
    A=binary:copy(<<"A">>,64),C=binary:copy(<<"C">>,64),
    Monitor= <<"6AD70491FB386719C71AAF32BFB7848398E7CA3DCAC2FAE7556F5120220F7423">>,
    ?assertEqual(<<"2 of 3 Devices answered in time; no answer from 6AD70491FB38.">>,
                 ba_session_calibration:unanswered([A,Monitor,C],#{A => x,C => y})),
    ?assertEqual(<<"1 of 3 Devices answered in time; no answer from 6AD70491FB38, CCCCCCCCCCCC.">>,
                 ba_session_calibration:unanswered([A,Monitor,C],#{A => x})),
    %% A Device in another member's plan answered, although its answer is not here yet.
    ?assertEqual(<<"2 of 3 Devices answered in time; no answer from 6AD70491FB38.">>,
                 ba_session_calibration:unanswered([A,Monitor,C],ba_session_calibration:heard(#{A => x},[[C,1,1,0]]))).


%% A microphone that does not open is tried again, then the Device only plays.
microphone_retry_test() ->
    Test=self(),
    Engine=spawn_link(fun Loop() -> receive {'$gen_call',From,Request} ->
        Test ! {asked,Request},gen_server:reply(From,{error,<<"busy">>}),Loop() end end),
    Next=fun(Message,S) -> {noreply,N}=ba_session_calibration:handle_info(Message,S),N end,
    Asked=fun(Op) -> receive {asked,R} -> ?assertNotEqual(nomatch,string:find(io_lib:format("~p",[R]),Op)) end end,
    %% Only the engine's answer: other tests can leave messages behind.
    Failure=fun() -> receive {_,{error,<<"busy">>}}=M -> M end end,
    Began=#{id => <<"A">>,engine => Engine,role => measure,retry_until => erlang:monotonic_time(millisecond)+60000},
    First=Next(open_again,Began),Asked("local_open"),
    Waiting=Next(Failure(),First),
    ?assertMatch(#{opening := _,role := measure},Waiting),
    Second=Next(receive open_again -> open_again after 3000 -> error(no_retry) end,Waiting),Asked("local_open"),
    Last=Next(Failure(),Second#{retry_until := erlang:monotonic_time(millisecond)-1}),Asked("speaker_open"),
    ?assertMatch(#{role := speaker,without_microphone := <<"busy">>},Last),
    unlink(Engine),exit(Engine,kill).

%% The round is planned with those that answered: from now, not from their
%% answers, which are old by then. The starter decides first.
partial_round_test() ->
    A=binary:copy(<<"A">>,64),C=binary:copy(<<"C">>,64),
    Entry=fun(T,N) -> #{<<"ready_ms">> => T,<<"outputs">> => N,<<"onboard">> => 1,<<"switch">> => 0,<<"reach_mm">> => 150} end,
    Stack=#{A => Entry(1000,1),C => Entry(2000,0)},
    ?assertMatch(#{<<"start_ms">> := 12000,<<"stack">> := [[A,1|_]]},ba_session_calibration:plan(9000,Stack)),
    ?assertMatch(#{<<"start_ms">> := 5000},ba_session_calibration:plan(0,Stack)),
    ?assert(ba_session_calibration:wait(A,[A,C])<ba_session_calibration:wait(C,[A,C])).

%% A round with known positions and delays. Mics: Device => {position, delay};
%% Outputs: {slot, Device, channel, onboard, position, lateness}.
round_of(Mics,Outputs) ->
    [Self|Others]=lists:sort(maps:keys(Mics)),
    Dist=fun(P,Q) -> math:sqrt(lists:sum([(X-Y)*(X-Y) || {X,Y} <- lists:zip(tuple_to_list(P),tuple_to_list(Q))])) end,
    T=fun(At,Late,M) -> {Pos,Delay}=maps:get(M,Mics),Late+Dist(At,Pos)/0.343+Delay end,
    Pair=fun({S,D,Ch,On,At,Late},M) -> #{slot => S,output_device => D,output_channel => Ch,onboard => On,arrival_ms => T(At,Late,M)} end,
    #{device => Self,pairs => [(Pair(O,Self))#{detected => true} || O <- Outputs],
      peers => [#{device => M,pairs => [Pair(O,M) || O <- Outputs]} || M <- Others]}.

%% Only a usable volume is a request.
volume_request_test() ->
    {calibration_volume,promise,3600000,Check}=ba_calibration_records:gossip_topic(<<"calibration_volume">>),
    Value=#{<<"round">> => binary:copy(<<"A">>,32),<<"volume">> => 50},
    ?assertEqual(ok,Check(Value)),
    [?assertError(_,Check(Value#{<<"volume">> := V})) || V <- [0,101,0.5]].

%% Speaker loudness comes back whatever each microphone's sensitivity, and a
%% microphone next to the speaker does not decide it. Two Devices cannot tell.
loudness_test() ->
    [A,B,C]=Ids=[binary:copy(<<L>>,64) || L <- "ABC"],
    Mics=#{A => {{0,0,0},3.0},B => {{2,0,0},8.0},C => {{0,3,0},1.0}},
    Outputs=[{1,A,1,true,{0,0,0},20.0},{2,B,1,true,{2,0,0},5.0},{3,C,1,true,{0,3,0},40.0}],
    Loud=#{1 => -6.0,2 => 0.0,3 => 9.0},Sensitive=#{A => 0.0,B => 12.0,C => -7.0},
    Level=fun(S,M) -> maps:get(S,Loud)+maps:get(M,Sensitive)+case lists:nth(S,Ids) of M -> 30.0; _ -> 0.0 end end,
    Levels=[{S,M,Level(S,M)} || S <- [1,2,3],M <- Ids],
    Got=ba_session_calibration:loudness(round_of(Mics,Outputs),Levels,#{A => [50,50]}),
    ?assertMatch([#{output_device := A,db := -6.0,volume := 50,microphones := 2},#{db := +0.0,volume := null},#{db := 9.0}],Got),
    Two=[L || {S,M,_}=L <- Levels,S<3,M=/=C],
    ?assertEqual([],ba_session_calibration:loudness(round_of(maps:remove(C,Mics),lists:sublist(Outputs,2)),Two,#{})),
    %% A second Device on A's computer: its microphone counts as next to A's speaker.
    D=binary:copy(<<"D">>,64),
    Shared=round_of(Mics#{D => {{0,0,0},5.0}},Outputs++[{4,D,1,true,{0,0,0},7.0}]),
    More=Levels++[{4,M,Level(1,M)} || M <- [B,C]]++[{4,A,50.0},{1,D,50.0}]++[{S,D,maps:get(S,Loud)} || S <- [2,3]],
    %% The middle is now between A's and B's.
    ?assertEqual([-3.0,3.0,12.0,-3.0],[Db || #{db := Db} <- ba_session_calibration:loudness(Shared,More,#{})]).
