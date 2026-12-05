-module(ba_audio_controls_tests).
-include_lib("eunit/include/eunit.hrl").

accepted_request_needs_worker_confirmation_test() ->
    Id= <<"start">>,
    {new,#{state := pending},Waiting}=ba_audio_controls:accept(broadcast,true,Id,#{}),
    Running=#{broadcast => #{state => running}},
    ?assertEqual(Waiting,ba_audio_controls:observed(Running,Waiting)),
    Applied=ba_audio_controls:applied(broadcast,Id,ok,Waiting),
    ?assertEqual(Applied,ba_audio_controls:observed(#{broadcast => #{state => starting}},Applied)),
    Done=ba_audio_controls:observed(Running,Applied),
    ?assertMatch(#{current := #{broadcast := #{request_id := Id,state := completed}}},ba_audio_controls:view(Done)),
    ?assertMatch({known,#{state := completed}},ba_audio_controls:accept(broadcast,true,Id,Done)).

late_completion_cannot_settle_superseding_request_test() ->
    {new,_,Old}=ba_audio_controls:accept(microphone,true,<<"first">>,#{}),
    {new,_,Next}=ba_audio_controls:accept(microphone,false,<<"second">>,Old),
    ?assertEqual(Next,ba_audio_controls:finished(microphone,<<"first">>,completed,Next)),
    ?assertMatch(#{current := #{microphone := #{state := pending,desired := false}},
        history := [#{request_id := <<"first">>,state := superseded}]},ba_audio_controls:view(Next)),
    ?assertEqual({error,audio_control_id_conflict},ba_audio_controls:accept(microphone,true,<<"second">>,Next)),
    ?assertMatch(#{current := #{microphone := #{state := failed}}},ba_audio_controls:view(ba_audio_controls:worker_down(Next))).

mute_waits_for_engine_confirmation_test() ->
    Id= <<"mute">>,
    {new,_,Waiting}=ba_audio_controls:accept(speaker,false,Id,#{}),
    Applied=ba_audio_controls:applied(speaker,Id,ok,Waiting),
    ?assertEqual(Applied,ba_audio_controls:observed(#{speaker => #{state => disabled}},Applied)),
    Failed=ba_audio_controls:finished(speaker,Id,{failed,<<"Could not confirm mute">>},Applied),
    ?assertMatch(#{current := #{speaker := #{state := failed,error := <<"Could not confirm mute">>}}},
        ba_audio_controls:view(Failed)).
