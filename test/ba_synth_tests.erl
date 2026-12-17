-module(ba_synth_tests).
-include_lib("eunit/include/eunit.hrl").

%% 4 s in all; each tone 30-80 ms in 10 ms steps, 100-10000 Hz in 100 Hz steps, neighbours differ.
random_tones_test() ->
    [begin
        Tones=ba_synth:random_tones(4000),
        ?assertEqual(4000,lists:sum([Ms || {_,Ms} <- Tones])),
        [?assert(Ms>=30 andalso Ms=<80 andalso Ms rem 10=:=0 andalso Hz>=100 andalso Hz=<10000 andalso Hz rem 100=:=0)
            || {Hz,Ms} <- Tones],
        Hzs=[Hz || {Hz,_} <- Tones],
        ?assertEqual([],[A || {A,B} <- lists:zip(lists:droplast(Hzs),tl(Hzs)),A=:=B])
     end || _ <- lists:seq(1,500)].
