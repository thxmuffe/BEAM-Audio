-module(ba_synth_tests).
-include_lib("eunit/include/eunit.hrl").

%% 3 s in all; each tone 200-800 ms in 10 ms steps, 500-3000 Hz in 100 Hz steps, neighbours differ.
random_tones_test() ->
    [begin
        Tones=ba_synth:random_tones(),
        ?assertEqual(3000,lists:sum([Ms || {_,Ms} <- Tones])),
        [?assert(Ms>=200 andalso Ms=<800 andalso Ms rem 10=:=0 andalso Hz>=500 andalso Hz=<3000 andalso Hz rem 100=:=0)
            || {Hz,Ms} <- Tones],
        Hzs=[Hz || {Hz,_} <- Tones],
        ?assertEqual([],[A || {A,B} <- lists:zip(lists:droplast(Hzs),tl(Hzs)),A=:=B])
     end || _ <- lists:seq(1,500)].
