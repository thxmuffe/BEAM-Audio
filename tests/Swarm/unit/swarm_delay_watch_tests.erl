-module(swarm_delay_watch_tests).
-include_lib("eunit/include/eunit.hrl").

state() -> #{self => <<"SELF">>,watch => undefined,children => #{},share => undefined,dirty => false,wanted => undefined}.
ns(Ms) -> Ms*1000000.
mono() -> erlang:monotonic_time(millisecond).
watching(Parent) -> (state())#{watch := #{writer => <<"w">>,parent => Parent,until => mono()+60000,granted => true}}.

%% With a Watch the cry goes up the neighbour it came through, once, merged with what is below it.
a_listener_answers_a_delay_watch_through_its_parent_and_floods_nothing_test() ->
    true=register(swarm_gossip,self()),
    try
        {noreply,A}=swarm_delay_watch:handle_cast({report,10,ns(1000)},watching(<<"parent">>)),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> error(flooded) after 0 -> ok end,
        ?assertMatch(#{listeners := 1,slowest := _},maps:get(share,A)),
        %% Its own delay goes up at once.
        receive {'$gen_cast',{fold,<<"parent">>,#{listeners := 1}}} -> ok after 0 -> error(not_sent_at_once) end,
        Child=swarm_fold:batch(2,ns(2*300),erlang:system_time(millisecond)),
        {noreply,B}=swarm_delay_watch:handle_cast({folded,<<"child">>,Child},A),
        C=swarm_delay_watch:send_up(B),
        receive {'$gen_cast',{fold,<<"parent">>,Summary}} ->
            ?assertMatch(#{listeners := 2,depth := 1},Summary),
            ?assert(maps:get(slowest,Summary)>=ns(300))
        after 100 -> error(no_summary) end,
        %% Nothing changed since: nothing more is sent.
        _=swarm_delay_watch:send_up(C),
        receive {'$gen_cast',{fold,_,_}} -> error(repeated) after 0 -> ok end
    after unregister(swarm_gossip) end.

a_listener_without_a_watch_floods_its_batch_test() ->
    true=register(swarm_gossip,self()),
    try
        {noreply,S}=swarm_delay_watch:handle_cast({report,10,ns(1000)},state()),
        receive {'$gen_cast',{make,session,<<"response">>,#{<<"count">> := 10,<<"sum_ns">> := _}}} -> ok
        after 100 -> error(not_flooded) end,
        ?assertEqual(state(),S),
        %% A Watch whose lease has run out is no Watch.
        Lapsed=(state())#{watch := #{writer => <<"w">>,parent => <<"parent">>,until => mono()-1,granted => true}},
        _=swarm_delay_watch:handle_cast({report,10,ns(1000)},Lapsed),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(lapsed_watch_used) end
    after unregister(swarm_gossip) end.

a_summary_that_has_gone_stale_leaves_the_next_summary_test() ->
    true=register(swarm_gossip,self()),
    try
        Now=erlang:system_time(millisecond),
        S=(watching(<<"parent">>))#{children := #{<<"old">> => swarm_fold:batch(1,ns(900),Now-30000),<<"new">> => swarm_fold:batch(1,ns(200),Now)}},
        Next=swarm_delay_watch:send_up(swarm_delay_watch:drop_stale(S)),
        ?assertEqual([<<"new">>],maps:keys(maps:get(children,Next))),
        receive {'$gen_cast',{fold,<<"parent">>,#{listeners := 1,slowest := Slowest}}} -> ?assert(Slowest<ns(300))
        after 100 -> error(no_summary) end
    after unregister(swarm_gossip) end.

a_path_closing_ends_the_watch_through_it_and_forgets_its_child_test() ->
    S=(watching(<<"parent">>))#{children := #{<<"child">> => swarm_fold:batch(1,ns(300),erlang:system_time(millisecond))}},
    {noreply,Other}=swarm_delay_watch:handle_cast({forget_peer,<<"child">>},S),
    ?assertEqual(#{},maps:get(children,Other)),
    ?assertMatch(#{parent := <<"parent">>},maps:get(watch,Other)),
    {noreply,Gone}=swarm_delay_watch:handle_cast({forget_peer,<<"parent">>},Other),
    ?assertEqual(undefined,maps:get(watch,Gone)).

%% The writer's Watch, asked again each second, is renewed once half its lease is gone.
the_writer_renews_its_delay_watch_only_when_half_the_lease_is_gone_test() ->
    true=register(swarm_gossip,self()),
    try
        {noreply,A}=swarm_delay_watch:handle_cast({want_delays,self()},state()),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,true}} -> ok after 100 -> error(not_asked) end,
        {noreply,B}=swarm_delay_watch:handle_cast({want_delays,self()},A),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,_}} -> error(asked_again) after 0 -> ok end,
        ?assertEqual(A,B),
        {noreply,_}=swarm_delay_watch:handle_cast({want_delays,self()},B#{wanted := mono()+20000}),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,true}} -> ok after 100 -> error(not_renewed) end
    after unregister(swarm_gossip) end.

a_writer_does_not_answer_its_own_delay_watch_test() ->
    ?assertEqual({noreply,state()},swarm_delay_watch:handle_cast({watched_delays,<<"SELF">>,<<"parent">>},state())).
