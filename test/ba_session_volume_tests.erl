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

%% Follow volume changes, not levels: each key press moves the Session's volume
%% one step from where it stands, never past 0 or 100.
step_test() ->
    ?assertEqual(94,ba_session_volume:stepped(none,-1)),
    ?assertEqual(100,ba_session_volume:stepped(none,1)),
    ?assertEqual(56,ba_session_volume:stepped(50,1)),
    ?assertEqual(44,ba_session_volume:stepped(50,-1)),
    ?assertEqual(100,ba_session_volume:stepped(97,1)),
    ?assertEqual(0,ba_session_volume:stepped(4,-1)),
    ?assertEqual(0,ba_session_volume:stepped(0,-1)),
    %% Up again from silence retraces the same steps.
    ?assertEqual(100,lists:foldl(fun(_,V) -> ba_session_volume:stepped(V,1) end,0,lists:seq(1,16))),
    ?assertEqual(13,ba_session_volume:stepped(6,1)),
    %% Sixteen presses take full volume to silence.
    ?assertEqual(0,lists:foldl(fun(_,V) -> ba_session_volume:stepped(V,-1) end,100,lists:seq(1,16))),
    {volume_step,promise,infinity,Check}=ba_session_volume:gossip_topic(<<"volume_step">>),
    [?assertEqual(ok,Check(V)) || V <- [0,56,100]],
    [?assertError(_,Check(V)) || V <- [-1,101,6.25]].

volume_record_test() ->
    {session_volume,promise,infinity,Check}=ba_session_volume:gossip_topic(<<"session_volume">>),
    [?assertEqual(ok,Check(V)) || V <- [0,13,100]],
    [?assertError(_,Check(V)) || V <- [-1,101,0.5]].
