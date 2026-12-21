-module(ba_speaker_tests).
-include_lib("eunit/include/eunit.hrl").

%% Without a Session clock there is no Response time: nothing starts or moves,
%% and the engine is not asked.
no_response_time_starts_and_moves_nothing_test() ->
    Engine=engine(self()),
    try
        ?assertEqual(waiting,ba_speaker:start(Engine,#{ssrc => 1,rate => 48000})),
        ?assertEqual(unchanged,ba_speaker:follow(Engine,1,200)),
        receive {engine,_} -> error(engine_asked) after 50 -> ok end
    after exit(Engine,kill) end.

%% Stopping names the owning attempt only when there is one.
stop_names_the_owner_when_given_test() ->
    Engine=engine(self()),
    try
        ok=ba_speaker:stop(Engine,7,undefined),
        receive {engine,First} -> ?assertEqual(#{op => stop_speaker,ssrc => 7},First) after 1000 -> error(no_stop) end,
        ok=ba_speaker:stop(Engine,7,<<"attempt">>),
        receive {engine,Second} -> ?assertEqual(#{op => stop_speaker,ssrc => 7,owner => <<"attempt">>},Second) after 1000 -> error(no_stop) end
    after exit(Engine,kill) end.

%% An engine that has gone does not hold up or crash the caller.
stop_survives_a_missing_engine_test() ->
    Engine=spawn(fun() -> ok end),
    Ref=monitor(process,Engine),receive {'DOWN',Ref,_,_,_} -> ok end,
    ?assertEqual(ok,ba_speaker:stop(Engine,7,undefined)).

engine(Parent) ->
    spawn(fun Loop() ->
        receive {'$gen_call',From,{command,Command}} -> Parent ! {engine,Command},gen_server:reply(From,{ok,#{}}),Loop() end
    end).
