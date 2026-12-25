-module(ba_session_volume_tests).
-include_lib("eunit/include/eunit.hrl").

%% Going on air does not change a volume that a Device on air has set; moving
%% the knob does. Without one, this Device's knob becomes the volume.
who_sets_the_volume_test() ->
    Set=fun() -> true end,Unset=fun() -> false end,
    {false,On}=ba_session_volume:heard(60,0,Set,off_air),
    ?assertMatch({false,_},ba_session_volume:heard(60,1000,Unset,On)),
    ?assertMatch({true,_},ba_session_volume:heard(60,6000,Unset,On)),
    ?assertMatch({false,_},ba_session_volume:heard(60,6000,Set,On)),
    {true,Moved}=ba_session_volume:heard(30,1000,Set,On),
    ?assertMatch({false,_},ba_session_volume:heard(30,2000,Set,Moved)),
    ?assertEqual({false,off_air},ba_session_volume:heard(none,3000,Unset,Moved)).

%% The same output gives the same mark in one Session, and another in the next.
shared_output_mark_test() ->
    Mark=ba_session_volume:mark(<<"S1">>,<<"mac:speaker">>),
    ?assertEqual(Mark,ba_session_volume:mark(<<"S1">>,<<"mac:speaker">>)),
    ?assertNotEqual(Mark,ba_session_volume:mark(<<"S1">>,<<"mac:headset">>)),
    ?assertNotEqual(Mark,ba_session_volume:mark(<<"S2">>,<<"mac:speaker">>)),
    ?assertEqual(none,ba_session_volume:mark(<<"S1">>,<<>>)),
    {volume_output,promise,infinity,Check}=ba_session_volume:gossip_topic(<<"volume_output">>),
    ?assertEqual(ok,Check(Mark)).

volume_record_test() ->
    {session_volume,promise,infinity,Check}=ba_session_volume:gossip_topic(<<"session_volume">>),
    [?assertEqual(ok,Check(V)) || V <- [0,13,100]],
    [?assertError(_,Check(V)) || V <- [-1,101,0.5]].
