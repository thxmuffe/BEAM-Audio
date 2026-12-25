-module(ba_session_volume_tests).
-include_lib("eunit/include/eunit.hrl").

%% Follow volume changes, not levels: each key press moves the Session's volume
%% one step from where it stands, never past 0 or 100.
step_test() ->
    ?assertEqual(94,ba_session_volume:stepped(100,-1)),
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
