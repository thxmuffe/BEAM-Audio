-module(ba_calibration_player_tests).
-export([init/1,start_link/0,handle_call/3,handle_cast/2]).
-include_lib("eunit/include/eunit.hrl").

%% Only a Device with a real speaker says anything about calibration.
who_can_play_test() ->
    ?assert(ba_calibration_player:can_play({unix,darwin},false,device)),
    ?assert(ba_calibration_player:can_play({win32,nt},false,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},true,device)),
    ?assertNot(ba_calibration_player:can_play({unix,darwin},false,null)),
    ?assert(ba_calibration_player:can_play(android,false,device)),
    ?assertNot(ba_calibration_player:can_play(android,true,device)),
    ?assertNot(ba_calibration_player:can_play({unix,linux},false,device)).

%% The engine names the hardware; Erlang decides what that means for calibration.
reach_from_device_type_test() ->
    ?assertEqual([80,150,200,300,350],[ba_calibration_player:reach_mm(T) ||
        T <- [<<"phone">>,<<"tablet">>,<<"laptop">>,<<"desktop">>,<<"all_in_one">>]]),
    ?assertEqual(150,ba_calibration_player:reach_mm(<<>>)).

%% A playback-only build never requests the microphone, even with full consent.
playback_role_test() ->
    ?assertEqual([skip,speaker,speaker],[ba_calibration_playback:role(R) || R <- [skip,measure,speaker]]).

%% One round without a controller, against a stand-in engine: the outputs open
%% without the microphone, and only a plan for this round, once ready, is played.
playback_process_test() ->
    Test=self(),
    Engine=spawn_link(fun Loop() -> receive {'$gen_call',From,Request} ->
        Test ! {asked,Request},gen_server:reply(From,{error,<<"busy">>}),Loop() end end),
    {ok,#{id := Id}=S,{continue,open}}=ba_calibration_playback:init(#{id => <<"A">>,self => <<"B">>,members => [<<"C">>,<<"B">>]}),
    Ready=S#{engine => Engine,format => #{output_channels => 2}},
    try
        Asked=ba_calibration_player:open(Engine,speaker,sweep),
        ?assertEqual({reply,{error,<<"busy">>}},gen_server:wait_response(Asked,1000)),
        receive {asked,R} -> ?assertNotEqual(nomatch,string:find(io_lib:format("~p",[R]),"speaker_open")) after 1000 -> error(not_asked) end,
        [?assertEqual({noreply,Ready},ba_calibration_playback:handle_info({round,Round,<<"C">>,V},Ready))
         || {Round,V} <- [{Id,#{<<"ready_ms">> => 1}},{Id,failed},{<<"other">>,#{<<"start_ms">> => 1}}]],
        Playing=Ready#{playing => true},
        ?assertEqual({noreply,Playing},ba_calibration_playback:handle_info(timeout,Playing)),
        ?assertEqual({noreply,Playing},ba_calibration_playback:handle_info({round,Id,<<"C">>,#{<<"start_ms">> => 1}},Playing))
    after process_flag(trap_exit,false),unlink(Engine),exit(Engine,kill) end.

%% Sweeps start 3.5 s apart, as in every earlier build. Runs start 300 ms apart. A Bluetooth output gets longer, and the silent slot
%% of an iPhone that changes speakers stays long enough for it.
starts_test() ->
    A=binary:copy(<<"A">>,64),
    ?assertEqual([0,3500,7000],ba_calibration_player:starts(sweep,[[A,1,1,0,150],[A,1,1,0,150,0]])),
    %% One rises, one falls, and they do not overlap.
    ?assertEqual([0,1500,1800],ba_calibration_player:starts(solfeggio,[[A,1,1,0,150],[A,1,1,0,150,0]])),
    ?assertEqual([0,1500,5000,5300,5600],ba_calibration_player:starts(solfeggio,[[A,2,2,1,80,1],[A,1,1,0,200,0]])).

%% A sweep's invitation is the one every build knows; older ones refuse the run's.
invitation_test() ->
    {calibration,_,_,Valid}=ba_calibration_records:gossip_topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    Members=[binary:copy(<<"1">>,64)],
    ?assertEqual(#{<<"members">> => Members},ba_calibration_player:invitation(Members,sweep,true)),
    [begin
         V=ba_calibration_player:invitation(Members,Sound,Apply),
         ?assertEqual(ok,Valid(V)),?assertEqual(Sound,ba_calibration_player:sound(V))
     end || Sound <- [sweep,solfeggio],Apply <- [true,false]],
    ?assertException(error,_,Valid(#{<<"members">> => Members,<<"sound">> => <<"other">>})).

without_controller_test() ->
    ?assertMatch({error,<<_/binary>>},ba_calibration:request({start,<<"self">>})),
    ?assertMatch({error,_},ba_calibration:request({place,#{}})),
    Id= <<"round">>, A= <<"peer">>,
    Plan=#{<<"start_ms">> => 1234},
    true=register(ba_local_calibration,self()),
    try
        ba_calibration:event({record,A,Id,#{<<"ready_ms">> => 1}}),
        ba_calibration:event({record,A,Id,Plan}),
        receive {round,Id,A,Value} -> ?assertEqual(Plan,Value)
        after 100 -> error(missing_plan) end
    after unregister(ba_local_calibration) end.

controller_events_test() ->
    Event={record,<<"peer">>,<<"round">>,#{<<"ready_ms">> => 1}},
    true=register(ba_calibration,self()),
    try
        ba_calibration:event(Event),
        receive {'$gen_cast',Event} -> ok after 100 -> error(missing_record) end
    after unregister(ba_calibration) end.

%% A Session opened before the application that brings the controller gets it too.
install_test() ->
    ok=swarm_session_scope:init(),
    Old=application:get_env(ba_device,calibration_controller),
    application:unset_env(ba_device,calibration_controller),
    try
        swarm_session_scope:run(<<"tab1">>,fun() ->
            {ok,Sup}=supervisor:start_link(swarm_session_scope:registration(ba_session_device_sup),?MODULE,<<"tab1">>),
            ?assertMatch([{ba_calibration,undefined,_,_}],supervisor:which_children(Sup)),
            ok=ba_calibration:install(?MODULE),
            ?assertMatch([{ba_calibration,Pid,_,_}] when is_pid(Pid),supervisor:which_children(Sup)),
            ?assertEqual(ok,ba_calibration:request(started)),
            unlink(Sup),Ref=monitor(process,Sup),exit(Sup,shutdown),receive {'DOWN',Ref,_,_,_} -> ok end
        end)
    after
        case Old of {ok,V} -> application:set_env(ba_device,calibration_controller,V);undefined -> application:unset_env(ba_device,calibration_controller) end,
        ets:delete(swarm_session_registry)
    end.

%% The supervisor and the controller of install_test/0.
init(controller) -> {ok,none};
init(Scope) ->
    ok=swarm_session_scope:enter(Scope),
    {ok,{#{},[#{id => ba_calibration,start => {ba_calibration,start_link,[]}}]}}.
start_link() -> gen_server:start_link(swarm_session_scope:registration(ba_calibration),?MODULE,controller,[]).
handle_call(started,_,S) -> {reply,ok,S}.
handle_cast(_,S) -> {noreply,S}.

%% Only a round of sweeps silences those who hear of it.
%% A turns record holds up to 32 turns; each member takes its own.
turns_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    One=[0,0,3000,-600,0,0,0,-8000],Two=[1,5000,3000,0,2500,2000,6000,-3000],
    ?assertEqual([Two],ba_calibration_player:own_turns(B,[A,B],[One,Two])),
    ?assertEqual([],ba_calibration_player:own_turns(B,[A],[One])),
    ?assertMatch([#{<<"device">> := A,<<"at_ms">> := 0},#{<<"device">> := B,<<"at_ms">> := 5000}],
                 ba_calibration_player:default_turns([A,B])),
    {calibration,neighbour_once,_,Valid}=ba_calibration_records:gossip_topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    Record=#{<<"for">> => [A,B],<<"start_ms">> => 1000,<<"turns">> => [One,Two]},
    ?assertEqual(ok,Valid(Record)),
    ?assertError(_,Valid(Record#{<<"turns">> => [[2|tl(One)]]})),
    ?assertError(_,Valid(Record#{<<"turns">> => lists:duplicate(33,One)})).

hush_test() ->
    Invite=fun(Sound) -> ba_calibration_player:invitation([<<"a">>],Sound,true) end,
    ?assertMatch({_,false},ba_calibration_player:hush_ms(Invite(sweep))),
    ?assertEqual(none,ba_calibration_player:hush_ms(Invite(solfeggio))),
    ?assertEqual(none,ba_calibration_player:hush_ms(#{<<"failed">> => <<"x">>})).

mixed_calibration_group_test() ->
    Snapshot=swarm_group:snapshot({resolved,swarm:current(),<<"/beamaudio/calibration/player">>,
        #{a => 1,b => 0,c => unknown,d => unknown}}),
    ?assertEqual([a,c],ba_calibration:participants(Snapshot,[#{author => P} || P <- [b,c,e]])).

reference_invitation_test() ->
    {calibration,_,_,Check}=ba_calibration_records:gossip_topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    A=binary:copy(<<"1">>,64),B=binary:copy(<<"2">>,64),
    V=ba_calibration_player:invitation([A,B],solfeggio,true),
    ?assertEqual(ok,Check(V#{<<"reference">> => A})),
    ?assertException(error,_,Check(V#{<<"reference">> => B})).
