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

%% Known positions and delays: the round's arrivals give back each Device's
%% playback lateness relative to the median Device, whatever its microphone
%% delay and distances, and one wrong reading moves the others by little.
offsets_test() ->
    [A,B,C]=[binary:copy(<<L>>,64) || L <- "ABC"],
    Mic=#{A => {0,0,0},B => {2,0,0},C => {0,3,0}},
    MicDelay=#{A => 3.0,B => 8.0,C => 1.0},
    %% A plays normal audio on a Bluetooth speaker 0.5 m away (channel 1)
    %% and has its own speaker (channel 2); B and C play their own speakers.
    Outputs=[{1,A,1,false,{0.5,0,0},200.0},{2,A,2,true,{0,0,0},20.0},
             {3,B,1,true,{2,0,0},5.0},{4,C,1,true,{0,3,0},40.0}],
    Dist=fun({X1,Y1,Z1},{X2,Y2,Z2}) -> math:sqrt((X1-X2)*(X1-X2)+(Y1-Y2)*(Y1-Y2)+(Z1-Z2)*(Z1-Z2)) end,
    T=fun(At,Late,M) -> Late+Dist(At,maps:get(M,Mic))/0.343+maps:get(M,MicDelay) end,
    Pair=fun({S,D,Ch,On,At,Late},M) -> #{slot => S,output_device => D,output_channel => Ch,onboard => On,arrival_ms => T(At,Late,M)} end,
    Own=[(Pair(O,A))#{detected => true} || O <- Outputs],
    Peers=[#{device => M,pairs => [Pair(O,M) || O <- Outputs]} || M <- [B,C]],
    Round=#{device => A,pairs => Own,peers => Peers},
    Got=ba_session_calibration:offsets(Round),
    %% Lateness 200, 5 and 40 ms: the median Device is C. A's speaker sits
    %% 0.5 m from A, which the two-way distances cannot see: within 1.5 ms.
    ?assert(abs(maps:get(A,Got)-160.0) =< 1.5),
    ?assert(abs(maps:get(B,Got)+35.0) =< 0.2),
    ?assert(abs(maps:get(C,Got)) =< 0.2),
    %% A 30 ms wrong reading of B's speaker at C moves A and C by under 2 ms.
    Wrong=[case P of #{device := C} -> P#{pairs := [case Q of #{slot := 3,arrival_ms := X} -> Q#{arrival_ms := X+30}; _ -> Q end || Q <- maps:get(pairs,P)]}; _ -> P end || P <- Peers],
    Got2=ba_session_calibration:offsets(Round#{peers := Wrong}),
    ?assert(abs(maps:get(A,Got2)-maps:get(A,Got)) =< 2.0),
    ?assert(abs(maps:get(C,Got2)) =< 2.0),
    ?assertEqual(#{},ba_session_calibration:offsets(null)).
