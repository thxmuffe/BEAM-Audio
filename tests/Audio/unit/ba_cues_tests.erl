-module(ba_cues_tests).
-include_lib("eunit/include/eunit.hrl").

%% Each member takes its own turns.
turns_test() ->
    One=ba_cues:turn(0,[0,3000,-600,0,0,0,-8000]),Two=ba_cues:turn(1,[5000,3000,0,2500,2000,6000,-3000]),
    ?assertEqual([[5000,3000,0,2500,2000,6000,-3000]],ba_cues:own_turns(1,<<One/binary,Two/binary>>)),
    ?assertEqual([],ba_cues:own_turns(1,One)),
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    ?assertMatch([#{<<"device">> := A,<<"at_ms">> := 0},#{<<"device">> := B,<<"at_ms">> := 5000}],
                 ba_cues:default_turns([A,B])).

%% The largest records of each kind are accepted and fit a signed gossip record.
records_fit_test() ->
    Session=binary:copy(<<"S">>,32),Author=binary:copy(<<"A">>,64),
    {_,Private}=crypto:generate_key(eddsa,ed25519),
    Topic= <<"calibrate:",(binary:copy(<<"A">>,32))/binary>>,
    {calibration,neighbour_once,_,Valid}=ba_calibration_records:gossip_topic(Topic),
    For=binary:copy(ba_cues:prefix(Author),8),
    Turns=#{<<"for">> => For,<<"start_ms">> => 1798834712879,
            <<"turns">> => binary:copy(ba_cues:turn(7,[600000,30000,-8000,150000,20000,20000,-8000]),32)},
    Sound=#{<<"for">> => For,<<"start_ms">> => 1798834712879,<<"ms">> => 30000,
            <<"path">> => binary:copy(<<-32000:16,-32000:16,-32000:16>>,32),
            <<"notes">> => binary:copy(<<29999:16,12000:16>>,64),
            <<"speakers">> => binary:copy(ba_cues:speaker(7,[8,-32000,-32000,-32000,-1000]),20)},
    [begin
         ?assertEqual(ok,Valid(V)),
         Signed=swarm_gossip_record:sign(#{session => Session,join => binary:copy(<<"B">>,128)},Author,Private,
                                         {Author,Topic,V},1798834712879000),
         ?assert(is_binary(Signed))
     end || V <- [Turns,Sound]],
    ?assertError(_,Valid(Turns#{<<"for">> := ba_cues:prefix(Author)})).

%% A channel is loudest when the moving sound is at its speaker, falling off
%% steeply, and the speakers' loudness together stays even.
chime_gains_test() ->
    Speakers=[[0,1,-200,0,0,0],[1,1,200,0,0,0]],Path=[[-200,0,0],[0,0,0],[200,0,0]],
    [{1,L},{2,L}]=ba_cues:chime_gains(0,Speakers,Path),
    [{1,R},{2,R}]=ba_cues:chime_gains(1,Speakers,Path),
    [L1,L2,L3]=L,
    ?assert(L1>0.99 andalso L2>0.7 andalso L3<0.02),
    ?assert(lists:all(fun({X,Y}) -> abs(X*X+Y*Y-1)<1.0e-6 end,lists:zip(L,R))),
    ?assertEqual([],ba_cues:chime_gains(1,[[0,1,0,0,0,0]],Path)),
    %% A computer's built-in speakers, beside the ones it plays on.
    ?assertMatch([{1,_},{2,_},{3,_}],ba_cues:chime_gains(0,[[0,3,0,0,0,65]|Speakers],Path)).
%% The levels a view shows are the ones each member's engine gets.
moving_levels_test() ->
    Self=binary:copy(<<"A">>,64),Peer=binary:copy(<<"B">>,64),
    Speaker=fun(D,X) -> #{<<"device">> => D,<<"channel">> => 1,<<"position">> => [X,0,0]} end,
    Levels=ba_cues:moving_levels(Self,[Peer],[Speaker(Self,-2),Speaker(Peer,2),Speaker(<<"elsewhere">>,0)],[[-2,0,0],[2,0,0]]),
    ?assertEqual([Self,Self,Peer,Peer],[D || #{device := D} <- Levels]),
    [#{gains := [Near,Far]}|_]=Levels,
    ?assert(Near>0.9 andalso Far<0.1).
