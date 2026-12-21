-module(ba_session_calibration_tests).
-include_lib("eunit/include/eunit.hrl").

%% A round that times out names the neighbours that never answered.
unanswered_test() ->
    A=binary:copy(<<"A">>,64),C=binary:copy(<<"C">>,64),
    Monitor= <<"6AD70491FB386719C71AAF32BFB7848398E7CA3DCAC2FAE7556F5120220F7423">>,
    ?assertEqual(<<"2 of 3 neighbours answered in time; no answer from 6AD70491FB38.">>,
                 ba_session_calibration:unanswered([A,Monitor,C],#{A => x,C => y})),
    ?assertEqual(<<"1 of 3 neighbours answered in time; no answer from 6AD70491FB38, CCCCCCCCCCCC.">>,
                 ba_session_calibration:unanswered([A,Monitor,C],#{A => x})).


%% A round with known positions and delays. Mics: Device => {position, delay};
%% Outputs: {slot, Device, channel, onboard, position, lateness}.
round_of(Mics,Outputs) ->
    [Self|Others]=lists:sort(maps:keys(Mics)),
    Dist=fun(P,Q) -> math:sqrt(lists:sum([(X-Y)*(X-Y) || {X,Y} <- lists:zip(tuple_to_list(P),tuple_to_list(Q))])) end,
    T=fun(At,Late,M) -> {Pos,Delay}=maps:get(M,Mics),Late+Dist(At,Pos)/0.343+Delay end,
    Pair=fun({S,D,Ch,On,At,Late},M) -> #{slot => S,output_device => D,output_channel => Ch,onboard => On,arrival_ms => T(At,Late,M)} end,
    #{device => Self,pairs => [(Pair(O,Self))#{detected => true} || O <- Outputs],
      peers => [#{device => M,pairs => [Pair(O,M) || O <- Outputs]} || M <- Others]}.

%% Each Device's playback lateness, relative to the median Device, comes back
%% whatever the microphone delays and distances; one wrong reading moves the
%% others by little.
offsets_test() ->
    [A,B,C]=[binary:copy(<<L>>,64) || L <- "ABC"],
    Mics=#{A => {{0,0,0},3.0},B => {{2,0,0},8.0},C => {{0,3,0},1.0}},
    Outputs=[{1,A,1,true,{0,0,0},20.0},{2,B,1,true,{2,0,0},5.0},{3,C,1,true,{0,3,0},40.0}],
    Round=round_of(Mics,Outputs),
    Got=ba_session_calibration:offsets(Round),
    ?assert(abs(maps:get(A,Got)) =< 0.2),
    ?assert(abs(maps:get(B,Got)+15.0) =< 0.2),
    ?assert(abs(maps:get(C,Got)-20.0) =< 0.2),
    Wrong=[case P of #{device := C} -> P#{pairs := [case Q of #{slot := 2,arrival_ms := X} -> Q#{arrival_ms := X+30}; _ -> Q end || Q <- maps:get(pairs,P)]}; _ -> P end
           || P <- maps:get(peers,Round)],
    Got2=ba_session_calibration:offsets(Round#{peers := Wrong}),
    ?assert(abs(maps:get(A,Got2)-maps:get(A,Got)) =< 2.0),
    ?assert(abs(maps:get(C,Got2)-maps:get(C,Got)) =< 2.0),
    ?assertEqual(#{},ba_session_calibration:offsets(null)).

%% A separate speaker is assumed nothing about but being within 15 m: with 3
%% microphones its lateness is only a range; with 5 its position and lateness
%% are fitted together.
separate_speaker_test() ->
    [A,B,C,D,E]=[binary:copy(<<L>>,64) || L <- "ABCDE"],
    Speaker={{4.0,1.5,2.2},200.0},
    Three=#{A => {{0,0,0},3.0},B => {{2,0,0},8.0},C => {{0,3,0},1.0}},
    Onboard=fun(Mics) -> [{I,M,2,true,Pos,10.0} || {I,{M,{Pos,_}}} <- lists:zip(lists:seq(2,map_size(Mics)+1),lists:sort(maps:to_list(Mics)))] end,
    Bt=fun() -> {Pos,Late}=Speaker,{1,A,1,false,Pos,Late} end,
    %% Every Device's playback output is its onboard one except A's.
    Play=fun(Mics) -> [case O of {S,M,2,true,P,L} when M=/=A -> {S,M,1,true,P,L}; _ -> O end || O <- Onboard(Mics)] end,
    R3=ba_session_calibration:offsets(round_of(Three,[Bt()|Play(Three)])),
    #{min := Lo,max := Hi,estimate := Mid}=maps:get(A,R3),
    ?assert(Lo < 190.0 andalso Hi > 190.0),
    ?assert(abs(Mid-(Lo+Hi)/2) =< 0.1 andalso abs(Mid-190.0) =< 15/0.343/2+0.1),
    ?assert(Hi-Lo =< 15/0.343+1),
    Five=Three#{D => {{1,1.5,2.5},4.0},E => {{3.5,3,0.4},6.0}},
    R5=ba_session_calibration:offsets(round_of(Five,[Bt()|Play(Five)])),
    %% A's speaker plays 200 ms late, every other Device 10 ms: median 10.
    ?assert(abs(maps:get(A,R5)-190.0) =< 1.0),
    [?assert(abs(maps:get(M,R5)) =< 0.2) || M <- [B,C,D,E]],
    %% One microphone detects a reflection 60 ms late instead of the direct
    %% sound: it is left out, with 3 microphones as with 5.
    Reflect=fun(Round,M) -> Round#{peers := [case P of #{device := M} -> P#{pairs := [case Q of #{slot := 1,arrival_ms := X} -> Q#{arrival_ms := X+60}; _ -> Q end
                                                                                       || Q <- maps:get(pairs,P)]}; _ -> P end || P <- maps:get(peers,Round)]} end,
    #{min := Lo2,max := Hi2}=maps:get(A,ba_session_calibration:offsets(Reflect(round_of(Three,[Bt()|Play(Three)]),C))),
    ?assert(Lo2 < 190.0 andalso Hi2 > 190.0 andalso Lo2 < Hi2),
    ?assert(abs(maps:get(A,ba_session_calibration:offsets(Reflect(round_of(Five,[Bt()|Play(Five)]),C)))-190.0) =< 1.0).

%% Native and Web can share a Bluetooth speaker and the laptop's microphone.
%% With only two physical microphone positions every default output is a
%% range, but the measured secondary onboard outputs still provide a reference.
all_defaults_separate_test() ->
    [Native,Web,Mac]=[binary:copy(<<L>>,64) || L <- "ABC"],
    Mics=#{Native => {{0,0,0},3.0},Web => {{0,0,0},8.0},Mac => {{3,0,0},2.0}},
    Speaker={1,1,0},
    Outputs=[{1,Native,1,false,Speaker,300.0},{2,Native,2,true,{0,0,0},10.0},
             {3,Web,1,false,Speaker,300.0},{4,Web,2,true,{0,0,0},10.0},
             {5,Mac,1,false,{2,1,0},80.0},{6,Mac,2,true,{3,0,0},10.0}],
    Round=round_of(Mics,Outputs),
    Got=ba_session_calibration:offsets(Round),
    ?assertEqual(3,map_size(Got)),
    #{min := Lo,max := Hi,estimate := N}=maps:get(Native,Got),
    #{estimate := W}=maps:get(Web,Got),
    ?assert(Lo =< 290.0 andalso Hi >= 290.0),
    ?assert(abs(N-W) =< 0.1),
    ?assert(abs(N-290.0) =< 15/0.343/2+0.1),
    %% Recomputing from Web's microphone yields the same corrections, without
    %% borrowing any saved correction or previously successful round.
    [WebRead]=[P || #{device := D}=P <- maps:get(peers,Round),D=:=Web],
    AsWeb=Round#{device := Web,pairs := [P#{detected => true} || P <- maps:get(pairs,WebRead)],
                 peers := [#{device => Native,pairs => maps:get(pairs,Round)}|
                           [P || #{device := D}=P <- maps:get(peers,Round),D=/=Web]]},
    ?assertEqual(Got,ba_session_calibration:offsets(AsWeb)),
    automatic_correction(AsWeb,W),
    ?assertEqual(#{},ba_session_calibration:offsets(Round#{pairs := [P#{detected => false} || P <- maps:get(pairs,Round)],peers := []})).

automatic_correction(Round,Expected) ->
    Id = <<"test-round">>,
    Arrivals=fun(Pairs) -> [[maps:get(slot,P),round(maps:get(arrival_ms,P)*1000),40] || P <- Pairs] end,
    Peers=#{Id => maps:from_list([{maps:get(device,P),Arrivals(maps:get(pairs,P))} || P <- maps:get(peers,Round)])},
    Result={Round#{round => Id},Peers},
    Old=os:getenv("BA_STATE_DIR"),
    Base=case os:getenv("TEMP") of false -> "/tmp";Temp -> Temp end,
    Dir=filename:join(Base,"ba-calibration-offset-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),{ok,_}=ba_settings:start_link(),
    try
        ok=ba_settings:put(output_correction_ms,0),
        ok=ba_session_calibration:apply_offsets(Result),
        ?assert(abs(ba_audio_engine:output_correction_ms()-Expected) =< 0.1),
        ?assertEqual(Id,ba_settings:get(output_correction_round,null)),
        %% Refreshing the same round replaces the correction, never adds it.
        ok=ba_session_calibration:apply_offsets(Result),
        ?assert(abs(ba_audio_engine:output_correction_ms()-Expected) =< 0.1),
        gen_server:stop(ba_settings),{ok,_}=ba_settings:start_link(),
        ?assert(abs(ba_audio_engine:output_correction_ms()-Expected) =< 0.1)
    after
        gen_server:stop(ba_settings),file:del_dir_r(Dir),
        case Old of false -> os:unsetenv("BA_STATE_DIR");_ -> os:putenv("BA_STATE_DIR",Old) end
    end.
