-module(ba_audio_worker_tests).
-include_lib("eunit/include/eunit.hrl").

%% A waiting worker initializes once and then sleeps. Changing its input wakes
%% it, and the next idle interval must still do no Session reads.
only_reconciles_on_input_test() ->
    Parent=self(),
    Session=spawn(fun Loop() ->
        receive
            {'$gen_call',From,audio_view} ->
                Parent ! read_audio_view,
                gen_server:reply(From,{false,unavailable}),
                Loop()
        end
    end),
    true=register(ba_session,Session),
    try
        {ok,Worker}=ba_audio_worker:start_link(Parent),
        try
            reconciled(Worker),
            idle(),
            ba_audio_worker:input_changed(Worker),
            reconciled(Worker),
            idle()
        after gen_server:stop(Worker) end
    after exit(Session,kill) end.

reconciled(Worker) ->
    receive {audio_state,Worker,_} -> ok after 1000 -> error(no_audio_state) end,
    receive read_audio_view -> ok after 1000 -> error(no_audio_view_read) end.

idle() -> receive read_audio_view -> error(idle_audio_view_read) after 550 -> ok end.
