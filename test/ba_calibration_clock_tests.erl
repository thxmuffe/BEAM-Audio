-module(ba_calibration_clock_tests).
-include_lib("eunit/include/eunit.hrl").

%% Everyone follows the clock of the same Device on air: the lowest ID.
reference_test() ->
    Offer=fun(D,Paused) -> #{source_key => ba_stream_payload:broadcast_source(),device => D,paused => Paused} end,
    View=fun(Own,Offers) -> #{broadcast_incarnation => Own,offers => Offers,
        subscriptions => #{1 => #{device => <<"a">>,ssrc => 7},2 => #{device => <<"c">>,ssrc => 9},3 => #{device => <<"d">>}}} end,
    Speakers=[#{ssrc => 9,sender_clock_us => 5000},#{ssrc => 7,sender_clock_us => -18300}],
    Read=fun(Own,Offers) -> ba_calibration_clock:reference(<<"b">>,View(Own,Offers),Speakers) end,
    ?assertEqual({sender,-18.3},Read(null,[Offer(<<"c">>,false),Offer(<<"a">>,false)])),
    ?assertEqual({sender,5.0},Read(null,[Offer(<<"c">>,false),Offer(<<"a">>,true)])),
    ?assertEqual({sender,-18.3},Read(<<"on air">>,[Offer(<<"a">>,false)])),
    ?assertEqual({self,0.0},Read(<<"on air">>,[Offer(<<"c">>,false)])),
    ?assertEqual(unknown,Read(null,[Offer(<<"d">>,false)])),
    ?assertEqual(unknown,Read(null,[])).

%% The clock keeps an even pace while the round lives, then follows again. A
%% clock that is a fault away is still set right.
hold_test() ->
    Test=self(),
    Sent=fun() -> receive {sent,{'$gen_cast',{command,_,C}}} -> C after 1000 -> error(nothing_sent) end end,
    Device=spawn_link(fun Loop() -> receive M -> Test ! {sent,M},Loop() end end),
    S0=#{port => Device,kind => shared,next => 1,calls => #{},revision => 0,clock => fun(_) -> 80000000 end},
    Rate=fun(Native,S) -> lists:foldl(fun(_,Acc) ->
            #{next := N}=Acc,
            {noreply,Next}=ba_audio_engine:handle_info({Device,{audio_event,
                #{id => N-1,event => <<"ok">>,op => clock,internal_ns => 1,session_ns => Native}}},Acc),Next
        end,S,lists:seq(1,5)) end,
    Map=fun Find() -> case Sent() of #{op := clock_map}=C -> C;_ -> Find() end end,
    Holder=spawn(fun() -> receive stop -> ok end end),
    {reply,ok,S1}=ba_audio_engine:handle_call(hold_clock,{Holder,make_ref()},S0),
    S2=Rate(0,S1),?assertMatch(#{correction_ppm := +0.0,step := false},Map()),
    {noreply,S3}=ba_audio_engine:handle_cast({clock_synced,300000},S2),
    S4=Rate(0,S3),?assertMatch(#{correction_ppm := +0.0,step := false},Map()),
    {noreply,S5}=ba_audio_engine:handle_cast({clock_synced,300000},S4),
    S6=Rate(-300000000,S5),?assertMatch(#{step := true},Map()),
    Holder ! stop,
    Down=receive {'DOWN',_,process,Holder,_}=D -> D after 1000 -> error(not_watched) end,
    {noreply,S7}=ba_audio_engine:handle_info(Down,S6),
    _=Rate(0,S7),#{correction_ppm := Ppm}=Map(),
    ?assert(abs(Ppm-80000000/300000)<0.001),
    unlink(Device),exit(Device,kill).
