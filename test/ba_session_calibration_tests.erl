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
