-module(swarm_watch_tests).
-include_lib("eunit/include/eunit.hrl").

now_ms() -> erlang:system_time(millisecond).
state() -> #{table => swarm_watch,self => <<"SELF">>,held => #{},asking => #{},blocks => #{}}.
watch(Interval,Until) -> #{<<"interval_ms">> => Interval,<<"expires_ms">> => Until}.

%% Every Device reports at its own point of the interval, the same one each time.
offset_puts_each_device_at_its_own_point_of_the_interval_test() ->
    Now=now_ms(),
    lists:foreach(fun(Interval) ->
        Delay=swarm_watch:offset(<<"SELF">>,Interval,Now),
        ?assert(Delay>=0 andalso Delay<Interval),
        ?assertEqual(erlang:phash2(<<"SELF">>,Interval),(Now+Delay) rem Interval),
        ?assertEqual(Delay,swarm_watch:offset(<<"SELF">>,Interval,Now))
    end,[5000,10000,60000]),
    Slots=lists:usort([erlang:phash2(<<N:32>>,10000) || N <- lists:seq(1,50)]),
    ?assert(length(Slots)>40).

a_watch_asks_only_for_integers_and_a_deadline_test() ->
    ?assertEqual(ok,swarm_watch:valid(watch(10000,now_ms()+1000))),
    ?assertError(_,swarm_watch:valid(watch(<<"10">>,1))),
    ?assertError(_,swarm_watch:valid((watch(10000,1))#{<<"more">> => 1})).

a_device_holds_four_askers_and_ignores_the_rest_test() ->
    Until=now_ms()+30000,
    Hold=fun(N,S) -> {noreply,Next}=swarm_watch:handle_cast({watched,<<"A",N>>,<<"id">>,watch(10000,Until)},S),Next end,
    Five=lists:foldl(Hold,state(),lists:seq(1,5)),
    ?assertEqual(4,map_size(maps:get(held,Five))),
    %% An asker it already holds renews, whatever the cap.
    {noreply,Renewed}=swarm_watch:handle_cast({watched,<<"A",1>>,<<"id">>,watch(20000,Until+5000)},Five),
    #{until := U,interval := I}=maps:get({<<"A",1>>,<<"id">>},maps:get(held,Renewed)),
    ?assertEqual({Until+5000,20000},{U,I}).

a_device_clamps_the_interval_it_is_asked_for_test() ->
    Until=now_ms()+30000,
    Interval=fun(Ask) ->
        {noreply,S}=swarm_watch:handle_cast({watched,<<"A">>,<<"id">>,watch(Ask,Until)},state()),
        maps:get(interval,maps:get({<<"A">>,<<"id">>},maps:get(held,S)))
    end,
    ?assertEqual([5000,10000,60000],[Interval(1),Interval(10000),Interval(3600000)]).

a_watch_that_lapsed_stops_reporting_test() ->
    Key={<<"A">>,<<"id">>},
    Held=#{Key => #{until => now_ms()-1,interval => 5000}},
    {noreply,S}=swarm_watch:handle_info({report,Key},(state())#{held := Held}),
    ?assertEqual(#{},maps:get(held,S)).

asking_again_renews_only_when_half_the_lease_is_gone_test() ->
    Now=now_ms(),
    {reply,Id,S1}=swarm_watch:handle_call({ask,10000,30000,<<"S">>},self(),state()),
    #{published := First}=maps:get(Id,maps:get(asking,S1)),
    ?assert(First>=Now+30000),
    {reply,Id,S2}=swarm_watch:handle_call({ask,10000,30000,<<"S">>},self(),S1),
    ?assertEqual(S1,S2),
    %% Another interval is another Watch.
    {reply,Other,S3}=swarm_watch:handle_call({ask,20000,30000,<<"S">>},self(),S2),
    ?assertNotEqual(Id,Other),
    Nearly=maps:update_with(Id,fun(E) -> E#{published := now_ms()+5000} end,maps:get(asking,S3)),
    {reply,Id,S4}=swarm_watch:handle_call({ask,10000,30000,<<"S">>},self(),S3#{asking := Nearly}),
    ?assert(maps:get(published,maps:get(Id,maps:get(asking,S4)))>=Now+30000),
    %% The lease granted never exceeds a minute.
    {reply,Long,S5}=swarm_watch:handle_call({ask,30000,600000,<<"S">>},self(),state()),
    ?assert(maps:get(published,maps:get(Long,maps:get(asking,S5)))=<now_ms()+60000).

%% The blocks of one report make a row; a block alone does not, and blocks too far apart are not one report.
blocks_make_a_row_only_when_the_report_is_whole_test() ->
    Table=ets:new(swarm_watch,[named_table,public,set]),
    try
        Report=ba_device_report:encode(#{<<"at_us">> => 1,<<"direct">> => [],<<"neighbours">> => [],
            <<"relayed">> => [],<<"media">> => [],<<"errors">> => []}),
        Half=byte_size(Report) div 2,<<A:Half/binary,B/binary>> =Report,
        Id= <<"watch">>,Author=binary:copy(<<"A">>,64),
        S0=(state())#{table := Table,asking := #{Id => #{interval => 5000,session => <<"S">>,published => now_ms()+9000}}},
        Block=fun(Data,More) -> #{<<"data">> => Data,<<"more">> => More} end,
        {noreply,S1}=swarm_watch:handle_cast({answer,Author,Id,0,Block(A,true)},S0),
        ?assertEqual([],swarm_watch:rows(Id)),
        {noreply,S2}=swarm_watch:handle_cast({answer,Author,Id,1,Block(B,false)},S1),
        ?assertMatch([{Author,#{<<"device">> := Author,<<"session">> := <<"S">>},Age}] when Age>=0,swarm_watch:rows(Id)),
        ?assertEqual(#{},maps:get(blocks,S2)),
        %% A Watch this Device did not ask for is ignored.
        {noreply,S3}=swarm_watch:handle_cast({answer,Author,<<"other">>,0,Block(Report,false)},S2),
        ?assertEqual([],swarm_watch:rows(<<"other">>)),
        ?assertEqual(S2,S3)
    after ets:delete(Table) end.

blocks_far_apart_are_not_one_report_test() ->
    Table=ets:new(swarm_watch,[named_table,public,set]),
    try
        Report=ba_device_report:encode(#{<<"at_us">> => 1,<<"direct">> => [],<<"neighbours">> => [],
            <<"relayed">> => [],<<"media">> => [],<<"errors">> => []}),
        Half=byte_size(Report) div 2,<<A:Half/binary,B/binary>> =Report,
        Id= <<"watch">>,Author=binary:copy(<<"A">>,64),
        Old=erlang:monotonic_time(millisecond)-10000,
        S0=(state())#{table := Table,asking := #{Id => #{interval => 5000,session => <<"S">>,published => now_ms()+9000}},
                      blocks := #{{Id,Author} => {Old,#{0 => {A,true}}}}},
        {noreply,S1}=swarm_watch:handle_cast({answer,Author,Id,1,#{<<"data">> => B,<<"more">> => false}},S0),
        ?assertEqual([],swarm_watch:rows(Id)),
        ?assertMatch(#{{Id,Author} := {_,#{1 := _}}},maps:get(blocks,S1))
    after ets:delete(Table) end.

%% Nothing is kept after the lease.
a_lapsed_watch_loses_its_rows_test() ->
    Table=ets:new(swarm_watch,[named_table,public,set]),
    try
        ets:insert(Table,[{{<<"gone">>,<<"D">>},#{},0},{{<<"kept">>,<<"D">>},#{},0}]),
        Asking=#{<<"gone">> => #{published => now_ms()-1},<<"kept">> => #{published => now_ms()+9000}},
        {noreply,S}=swarm_watch:handle_info(tick,(state())#{table := Table,asking := Asking}),
        ?assertEqual([<<"kept">>],maps:keys(maps:get(asking,S))),
        ?assertEqual([],swarm_watch:rows(<<"gone">>)),
        ?assertMatch([_],swarm_watch:rows(<<"kept">>))
    after ets:delete(Table) end.

problem_sample_test() ->
    Notice=#{<<"problems_per_s">> => 1,<<"quiet_ppm">> => 50000,
             <<"closer_ppm">> => 1000000,<<"expires_ms">> => 20000},
    ?assertEqual(ok,swarm_problem_watch:valid_notice(Notice)),
    ?assertNot(swarm_problem_watch:choose(<<"ok">>,Notice,50001)),
    ?assert(swarm_problem_watch:choose(<<"closer">>,Notice,1000000)),
    Report=#{<<"health">> => <<"ok">>,<<"details">> => #{},<<"seq">> => 2,<<"expires_ms">> => 20000},
    ?assertEqual(ok,swarm_problem_watch:valid_report(Report)),
    ?assertException(error,_,swarm_problem_watch:valid_report(Report#{<<"health">> := <<"other">>})),
    S=#{sample => #{id => a,until => 20000,budget => 1,received => 0,dropped => 0,rows => []}},
    First=swarm_problem_watch:receive_report(p,a,Report,1000,S),
    ?assertEqual(First,swarm_problem_watch:receive_report(p,a,Report#{<<"seq">> := 1},2000,First)),
    Trouble=Report#{<<"health">> := <<"closer">>},
    ?assertMatch(#{sample := #{dropped := 1,received := 2,problems := 1,rows := [#{device := p}]}},
                 swarm_problem_watch:receive_report(q,a,Trouble,1001,First)),
    ?assertEqual(First,swarm_problem_watch:receive_report(q,a,Report,20000,First)).

healthy_sampling_yields_first_test() ->
    S=#{until => 20000,since => 0,budget => 20,quiet => 100000,closer => 1000000},
    Adjust=fun(OK,Bad) -> swarm_problem_watch:adjust(10000,S#{received => OK+Bad,problems => Bad}) end,
    ?assertMatch(#{quiet := 50000,closer := 1000000},Adjust(200,40)),
    ?assertMatch(#{quiet := 25000,closer := 1000000},Adjust(100,175)),
    ?assertMatch(#{quiet := 0,closer := 1000000},Adjust(100,200)),
    Busy=Adjust(100,201),
    ?assertMatch(#{quiet := 0,closer := 500000},Busy),
    ?assertMatch(#{quiet := 0,closer := 1000000},
                 swarm_problem_watch:adjust(10000,Busy#{received := 0,problems := 0})).
