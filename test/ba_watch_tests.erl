-module(ba_watch_tests).
-include_lib("eunit/include/eunit.hrl").

now_ms() -> erlang:system_time(millisecond).
state() -> #{table => ba_watch,self => <<"SELF">>,held => #{},asking => #{},blocks => #{},
             watch => undefined,children => #{},share => undefined,dirty => false,wanted => undefined}.
ns(Ms) -> Ms*1000000.
mono() -> erlang:monotonic_time(millisecond).
watching(Parent) -> (state())#{watch := #{writer => <<"w">>,parent => Parent,until => mono()+60000,granted => true}}.
watch(Interval,Until) -> #{<<"interval_ms">> => Interval,<<"expires_ms">> => Until}.

%% Every Device reports at its own point of the interval, the same one each time.
offset_puts_each_device_at_its_own_point_of_the_interval_test() ->
    Now=now_ms(),
    lists:foreach(fun(Interval) ->
        Delay=ba_watch:offset(<<"SELF">>,Interval,Now),
        ?assert(Delay>=0 andalso Delay<Interval),
        ?assertEqual(erlang:phash2(<<"SELF">>,Interval),(Now+Delay) rem Interval),
        ?assertEqual(Delay,ba_watch:offset(<<"SELF">>,Interval,Now))
    end,[5000,10000,60000]),
    Slots=lists:usort([erlang:phash2(<<N:32>>,10000) || N <- lists:seq(1,50)]),
    ?assert(length(Slots)>40).

a_watch_asks_only_for_integers_and_a_deadline_test() ->
    ?assertEqual(ok,ba_watch:valid(watch(10000,now_ms()+1000))),
    ?assertError(_,ba_watch:valid(watch(<<"10">>,1))),
    ?assertError(_,ba_watch:valid((watch(10000,1))#{<<"more">> => 1})).

a_device_holds_four_askers_and_ignores_the_rest_test() ->
    Until=now_ms()+30000,
    Hold=fun(N,S) -> {noreply,Next}=ba_watch:handle_cast({watched,<<"A",N>>,<<"id">>,watch(10000,Until)},S),Next end,
    Five=lists:foldl(Hold,state(),lists:seq(1,5)),
    ?assertEqual(4,map_size(maps:get(held,Five))),
    %% An asker it already holds renews, whatever the cap.
    {noreply,Renewed}=ba_watch:handle_cast({watched,<<"A",1>>,<<"id">>,watch(20000,Until+5000)},Five),
    #{until := U,interval := I}=maps:get({<<"A",1>>,<<"id">>},maps:get(held,Renewed)),
    ?assertEqual({Until+5000,20000},{U,I}).

a_device_clamps_the_interval_it_is_asked_for_test() ->
    Until=now_ms()+30000,
    Interval=fun(Ask) ->
        {noreply,S}=ba_watch:handle_cast({watched,<<"A">>,<<"id">>,watch(Ask,Until)},state()),
        maps:get(interval,maps:get({<<"A">>,<<"id">>},maps:get(held,S)))
    end,
    ?assertEqual([5000,10000,60000],[Interval(1),Interval(10000),Interval(3600000)]).

a_watch_that_lapsed_stops_reporting_test() ->
    Key={<<"A">>,<<"id">>},
    Held=#{Key => #{until => now_ms()-1,interval => 5000}},
    {noreply,S}=ba_watch:handle_info({report,Key},(state())#{held := Held}),
    ?assertEqual(#{},maps:get(held,S)).

asking_again_renews_only_when_half_the_lease_is_gone_test() ->
    Now=now_ms(),
    {reply,Id,S1}=ba_watch:handle_call({ask,10000,30000,<<"S">>},self(),state()),
    #{published := First}=maps:get(Id,maps:get(asking,S1)),
    ?assert(First>=Now+30000),
    {reply,Id,S2}=ba_watch:handle_call({ask,10000,30000,<<"S">>},self(),S1),
    ?assertEqual(S1,S2),
    %% Another interval is another Watch.
    {reply,Other,S3}=ba_watch:handle_call({ask,20000,30000,<<"S">>},self(),S2),
    ?assertNotEqual(Id,Other),
    Nearly=maps:update_with(Id,fun(E) -> E#{published := now_ms()+5000} end,maps:get(asking,S3)),
    {reply,Id,S4}=ba_watch:handle_call({ask,10000,30000,<<"S">>},self(),S3#{asking := Nearly}),
    ?assert(maps:get(published,maps:get(Id,maps:get(asking,S4)))>=Now+30000),
    %% The lease granted never exceeds a minute.
    {reply,Long,S5}=ba_watch:handle_call({ask,30000,600000,<<"S">>},self(),state()),
    ?assert(maps:get(published,maps:get(Long,maps:get(asking,S5)))=<now_ms()+60000).

%% The blocks of one report make a row; a block alone does not, and blocks too far apart are not one report.
blocks_make_a_row_only_when_the_report_is_whole_test() ->
    Table=ets:new(ba_watch,[named_table,public,set]),
    try
        Report=ba_connection_map:encode_report(#{<<"at_us">> => 1,<<"direct">> => [],<<"neighbours">> => [],
            <<"relayed">> => [],<<"media">> => [],<<"errors">> => []}),
        Half=byte_size(Report) div 2,<<A:Half/binary,B/binary>> =Report,
        Id= <<"watch">>,Author=binary:copy(<<"A">>,64),
        S0=(state())#{table := Table,asking := #{Id => #{interval => 5000,session => <<"S">>,published => now_ms()+9000}}},
        Block=fun(Data,More) -> #{<<"data">> => Data,<<"more">> => More} end,
        {noreply,S1}=ba_watch:handle_cast({answer,Author,Id,0,Block(A,true)},S0),
        ?assertEqual([],ba_watch:rows(Id)),
        {noreply,S2}=ba_watch:handle_cast({answer,Author,Id,1,Block(B,false)},S1),
        ?assertMatch([{Author,#{<<"device">> := Author,<<"session">> := <<"S">>},Age}] when Age>=0,ba_watch:rows(Id)),
        ?assertEqual(#{},maps:get(blocks,S2)),
        %% A Watch this Device did not ask for is ignored.
        {noreply,S3}=ba_watch:handle_cast({answer,Author,<<"other">>,0,Block(Report,false)},S2),
        ?assertEqual([],ba_watch:rows(<<"other">>)),
        ?assertEqual(S2,S3)
    after ets:delete(Table) end.

blocks_far_apart_are_not_one_report_test() ->
    Table=ets:new(ba_watch,[named_table,public,set]),
    try
        Report=ba_connection_map:encode_report(#{<<"at_us">> => 1,<<"direct">> => [],<<"neighbours">> => [],
            <<"relayed">> => [],<<"media">> => [],<<"errors">> => []}),
        Half=byte_size(Report) div 2,<<A:Half/binary,B/binary>> =Report,
        Id= <<"watch">>,Author=binary:copy(<<"A">>,64),
        Old=erlang:monotonic_time(millisecond)-10000,
        S0=(state())#{table := Table,asking := #{Id => #{interval => 5000,session => <<"S">>,published => now_ms()+9000}},
                      blocks := #{{Id,Author} => {Old,#{0 => {A,true}}}}},
        {noreply,S1}=ba_watch:handle_cast({answer,Author,Id,1,#{<<"data">> => B,<<"more">> => false}},S0),
        ?assertEqual([],ba_watch:rows(Id)),
        ?assertMatch(#{{Id,Author} := {_,#{1 := _}}},maps:get(blocks,S1))
    after ets:delete(Table) end.

%% Nothing is kept after the lease.
a_lapsed_watch_loses_its_rows_test() ->
    Table=ets:new(ba_watch,[named_table,public,set]),
    try
        ets:insert(Table,[{{<<"gone">>,<<"D">>},#{},0},{{<<"kept">>,<<"D">>},#{},0}]),
        Asking=#{<<"gone">> => #{published => now_ms()-1},<<"kept">> => #{published => now_ms()+9000}},
        {noreply,S}=ba_watch:handle_info(tick,(state())#{table := Table,asking := Asking}),
        ?assertEqual([<<"kept">>],maps:keys(maps:get(asking,S))),
        ?assertEqual([],ba_watch:rows(<<"gone">>)),
        ?assertMatch([_],ba_watch:rows(<<"kept">>))
    after ets:delete(Table) end.

%% ---- The delay Watch ----
%% With a Watch the cry goes up the neighbour it came through, once, merged with what is below it.
a_listener_answers_a_delay_watch_through_its_parent_and_floods_nothing_test() ->
    true=register(ba_gossip,self()),
    try
        {noreply,A}=ba_watch:handle_cast({report,10,ns(1000)},watching(<<"parent">>)),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> error(flooded) after 0 -> ok end,
        ?assertMatch(#{listeners := 1,slowest := _},maps:get(share,A)),
        %% Its own delay goes up at once.
        receive {'$gen_cast',{fold,<<"parent">>,#{listeners := 1}}} -> ok after 0 -> error(not_sent_at_once) end,
        Child=ba_fold:batch(2,ns(2*300),erlang:system_time(millisecond)),
        {noreply,B}=ba_watch:handle_cast({folded,<<"child">>,Child},A),
        C=ba_watch:send_up(B),
        receive {'$gen_cast',{fold,<<"parent">>,Summary}} ->
            ?assertMatch(#{listeners := 2,depth := 1},Summary),
            ?assert(maps:get(slowest,Summary)>=ns(300))
        after 100 -> error(no_summary) end,
        %% Nothing changed since: nothing more is sent.
        _=ba_watch:send_up(C),
        receive {'$gen_cast',{fold,_,_}} -> error(repeated) after 0 -> ok end
    after unregister(ba_gossip) end.

a_listener_without_a_watch_floods_its_batch_test() ->
    true=register(ba_gossip,self()),
    try
        {noreply,S}=ba_watch:handle_cast({report,10,ns(1000)},state()),
        receive {'$gen_cast',{make,session,<<"response">>,#{<<"count">> := 10,<<"sum_ns">> := _}}} -> ok
        after 100 -> error(not_flooded) end,
        ?assertEqual(state(),S),
        %% A Watch whose lease has run out is no Watch.
        Lapsed=(state())#{watch := #{writer => <<"w">>,parent => <<"parent">>,until => mono()-1,granted => true}},
        _=ba_watch:handle_cast({report,10,ns(1000)},Lapsed),
        receive {'$gen_cast',{make,session,<<"response">>,_}} -> ok after 100 -> error(lapsed_watch_used) end
    after unregister(ba_gossip) end.

a_summary_that_has_gone_stale_leaves_the_next_summary_test() ->
    true=register(ba_gossip,self()),
    try
        Now=erlang:system_time(millisecond),
        S=(watching(<<"parent">>))#{children := #{<<"old">> => ba_fold:batch(1,ns(900),Now-30000),<<"new">> => ba_fold:batch(1,ns(200),Now)}},
        Next=ba_watch:send_up(ba_watch:drop_stale(S)),
        ?assertEqual([<<"new">>],maps:keys(maps:get(children,Next))),
        receive {'$gen_cast',{fold,<<"parent">>,#{listeners := 1,slowest := Slowest}}} -> ?assert(Slowest<ns(300))
        after 100 -> error(no_summary) end
    after unregister(ba_gossip) end.

a_path_closing_ends_the_watch_through_it_and_forgets_its_child_test() ->
    S=(watching(<<"parent">>))#{children := #{<<"child">> => ba_fold:batch(1,ns(300),erlang:system_time(millisecond))}},
    {noreply,Other}=ba_watch:handle_cast({forget_peer,<<"child">>},S),
    ?assertEqual(#{},maps:get(children,Other)),
    ?assertMatch(#{parent := <<"parent">>},maps:get(watch,Other)),
    {noreply,Gone}=ba_watch:handle_cast({forget_peer,<<"parent">>},Other),
    ?assertEqual(undefined,maps:get(watch,Gone)).

%% The writer's Watch, asked again each second, is renewed once half its lease is gone.
the_writer_renews_its_delay_watch_only_when_half_the_lease_is_gone_test() ->
    true=register(ba_gossip,self()),
    try
        {noreply,A}=ba_watch:handle_cast({want_delays,self()},state()),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,true}} -> ok after 100 -> error(not_asked) end,
        {noreply,B}=ba_watch:handle_cast({want_delays,self()},A),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,_}} -> error(asked_again) after 0 -> ok end,
        ?assertEqual(A,B),
        {noreply,_}=ba_watch:handle_cast({want_delays,self()},B#{wanted := mono()+20000}),
        receive {'$gen_cast',{make,self,<<"watch_delay">>,true}} -> ok after 100 -> error(not_renewed) end
    after unregister(ba_gossip) end.

a_writer_does_not_answer_its_own_delay_watch_test() ->
    ?assertEqual({noreply,state()},ba_watch:handle_cast({watched_delays,<<"SELF">>,<<"parent">>},state())).
