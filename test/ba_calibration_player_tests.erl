-module(ba_calibration_player_tests).
-include_lib("eunit/include/eunit.hrl").

%% Only a Device with a real speaker says anything about calibration.
who_can_play_test() ->
    ?assert(ba_calibration_player:can_play({unix,darwin},false,device)),
    ?assert(ba_calibration_player:can_play({win32,nt},false,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},true,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},false,null)),
    ?assertNot(ba_calibration_player:can_play({unix,linux},false,device)).
