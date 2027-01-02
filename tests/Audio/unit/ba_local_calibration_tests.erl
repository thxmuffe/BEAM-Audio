-module(ba_local_calibration_tests).
-include_lib("eunit/include/eunit.hrl").

%% The output playing gets a built-in speaker's delay plus how much later it
%% was heard; without both heard, or a calibrated built-in, it gets none.
compared_test() ->
    Tv=#{id => <<"tv">>,name => <<"TV">>,onboard => false,channels => 2},
    Own=#{id => <<"own">>,name => <<"Built-in">>,onboard => true,channels => 2},
    Pair=fun(C,Ms,SNR) -> #{slot => C,arrival_ms => Ms,ir_snr_db => SNR,reference_input => true} end,
    Pairs=[Pair(1,139.0,40),Pair(2,141.0,40),Pair(3,-21.0,40),Pair(4,600.0,3)],
    Delays=[#{id => <<"own">>,ms => -0.5}],
    ?assertMatch({ok,#{id := <<"tv">>,name := <<"TV">>},160.5},ba_local_calibration:compared([Tv,Own],Pairs,Delays)),
    ?assertMatch({error,_},ba_local_calibration:compared([Tv,Own],[Pair(3,-21.0,40)],Delays)),
    ?assertMatch({error,_},ba_local_calibration:compared([Tv,Own],Pairs,[])),
    ?assertMatch({error,_},ba_local_calibration:compared([Own,Tv],Pairs,Delays)).
