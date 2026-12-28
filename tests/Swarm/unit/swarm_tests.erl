-module(swarm_tests).
-include_lib("eunit/include/eunit.hrl").

await_returns_every_answer_of_its_own_question_test() ->
    Ref=make_ref(),Other=make_ref(),
    self() ! {swarm,Ref,{reply,a,#{n => 1}}},
    self() ! {swarm,Other,{reply,b,#{n => 9}}},
    self() ! {swarm,Ref,{reply,c,#{n => 2}}},
    self() ! {swarm,Ref,{done,ok}},
    ?assertEqual({ok,[{a,#{n => 1}},{c,#{n => 2}}]},swarm:await(Ref)),
    receive {swarm,Other,{reply,b,_}} -> ok after 0 -> error(took_another_answer) end.

%% No Session runs here, so nobody can be asked: the caller still gets an end.
a_question_that_cannot_be_asked_ends_with_a_reason_test() ->
    {ok,Ref}=swarm:request(swarm:current(),devices,#{idle_ms => 10,timeout_ms => 20}),
    ?assertMatch({error,_},swarm:await(Ref)),
    receive Unexpected -> error(Unexpected) after 50 -> ok end.
