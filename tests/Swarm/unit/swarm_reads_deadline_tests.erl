-module(swarm_reads_deadline_tests).
-include_lib("eunit/include/eunit.hrl").

expired_read_is_rejected_before_it_is_sent_test() ->
    S=#{waiting => #{}},
    Deadline=erlang:monotonic_time(millisecond)-1,
    ?assertEqual({reply,{error,timeout},S},
        swarm_reads:handle_call({read,<<"peer">>,#{},Deadline,make_ref()},undefined,S)).

late_answer_cannot_complete_a_read_test() ->
    Ref=make_ref(),
    Id= <<"request">>,Peer= <<"peer">>,
    S=#{waiting => #{Id => #{from => {self(),Ref},peer => Peer,blocks => #{},
        deadline => erlang:monotonic_time(millisecond)-1}}},
    ?assertEqual({noreply,#{waiting => #{}}},
        swarm_reads:handle_cast({block,Peer,Id,0,#{<<"data">> => <<>>,<<"more">> => false}},S)),
    receive {Ref,{error,timeout}} -> ok after 1000 -> error(no_timeout_reply) end.

caller_exit_cancels_retry_and_discards_late_blocks_test() ->
    Caller=spawn(fun() -> receive stop -> ok end end),
    Owner=monitor(process,Caller),Timer=erlang:send_after(60000,self(),unused),
    Id= <<"abandoned">>,
    S=#{waiting => #{Id => #{monitor => Owner,timers => [Timer],token => make_ref()}}},
    exit(Caller,kill),
    Down=receive {'DOWN',Owner,process,Caller,_}=D -> D after 1000 -> error(no_down) end,
    {noreply,Empty}=swarm_reads:handle_info(Down,S),
    ?assertEqual(#{waiting => #{}},Empty),
    ?assertEqual(false,erlang:read_timer(Timer)),
    ?assertEqual({noreply,Empty},swarm_reads:handle_info({retry,Id},Empty)),
    ?assertEqual({noreply,Empty},swarm_reads:handle_cast(
        {block,<<"peer">>,Id,0,#{<<"data">> => <<>>,<<"more">> => false}},Empty)).

cancellation_token_survives_a_changed_request_id_test() ->
    Token=make_ref(),OtherToken=make_ref(),
    Ref=monitor(process,self()),Timer=erlang:send_after(60000,self(),unused),
    Other=#{token => OtherToken},
    S=#{waiting => #{<<"retried-id">> => #{token => Token,monitor => Ref,timers => [Timer]},<<"other">> => Other}},
    ?assertEqual({noreply,#{waiting => #{<<"other">> => Other}}},swarm_reads:handle_cast({cancel,Token},S)),
    ?assertEqual(false,erlang:read_timer(Timer)).

reply_uses_receiving_scope_test() ->
    Owner=self(),
    Request=swarm_session_scope:run(<<"home">>,fun() ->
        swarm:reply_handle(fun(Result) ->
            Owner ! {swarm_session_scope:current(),Result},ok
        end)
    end),
    swarm_session_scope:run(<<"concert">>,fun() ->
        ok=swarm:reply(Request,{error,refused}),
        ?assertEqual(<<"concert">>,swarm_session_scope:current())
    end),
    receive {<<"home">>,{error,refused}} -> ok after 1000 -> error(wrong_scope) end.
