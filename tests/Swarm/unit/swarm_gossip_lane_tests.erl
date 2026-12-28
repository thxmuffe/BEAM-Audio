%% The queue a lane keeps between the Device lane and the process doing the work.
-module(swarm_gossip_lane_tests).
-include_lib("eunit/include/eunit.hrl").

now_ms() -> erlang:system_time(millisecond).
record(Author,Topic,Value,Rev) ->
    {delivered,#{author => Author,subject => Author,topic => Topic,value => Value,revision => Rev}}.
publication(Author,Source,Rev) -> record(Author,<<"publication:",Source/binary>>,#{<<"offer">> => null,<<"refresh_levels">> => false},Rev).

%% The stream lane, with this process as the stream host it waits for.
with_lane(F) ->
    true=register(ba_stream_host,self()),
    {ok,Lane}=swarm_gossip_lane:start_link(ba_stream_lane,ba_stream_host),
    Send=fun(Event) -> swarm_gossip_lane:send(ba_stream_lane,ba_stream_gossip,Event) end,
    try F(Send,Lane)
    after gen_server:stop(Lane),unregister(ba_stream_host),flush() end.
flush() -> receive _ -> flush() after 0 -> ok end.
heard() -> receive {publication,A,#{<<"source">> := K,<<"revision">> := R}} -> {A,K,R};{stream_setup,_,R,{Kind,_,_}} -> {Kind,R} after 100 -> none end.
take() -> receive {'$gen_call',From,gossip_taken} -> gen_server:reply(From,ok) after 1000 -> error(not_asked) end.
all() -> case heard() of none -> [];M -> take(),[M|all()] end.

%% While the worker is busy nothing more is put in its queue; of what waits,
%% only the newest revision is handed over.
a_busy_worker_gets_the_newest_only_when_it_is_ready_test() ->
    with_lane(fun(Send,_) ->
        [Send(publication(<<"A">>,<<"music">>,Rev)) || Rev <- [1,2,3,4]],
        Send(publication(<<"B">>,<<"music">>,1)),
        ?assertEqual({<<"A">>,<<"music">>,1},heard()),
        ?assertEqual(none,heard()),
        take(),
        ?assertEqual([{<<"A">>,<<"music">>,4},{<<"B">>,<<"music">>,1}],all())
    end).

%% What waits is counted, also while the lane itself is stuck.
waiting_records_are_counted_test() ->
    with_lane(fun(Send,Lane) ->
        ?assertEqual(#{<<"stream">> => 0},swarm_gossip_owners:waiting()),
        [Send(publication(<<"A">>,<<"music">>,Rev)) || Rev <- [1,2,3]],Send(publication(<<"B">>,<<"music">>,1)),
        _=sys:get_state(Lane),
        ?assertEqual(#{<<"stream">> => 2},swarm_gossip_owners:waiting()),
        ok=sys:suspend(Lane),
        Send(publication(<<"C">>,<<"music">>,1)),
        ?assertEqual(#{<<"stream">> => 3},swarm_gossip_owners:waiting()),
        ok=sys:resume(Lane),
        _=heard(),take(),_=all(),
        ?assertEqual(#{<<"stream">> => 0},swarm_gossip_owners:waiting())
    end).

%% Records that wait may have come in any order: the same ones are handed over.
the_order_of_arrival_does_not_matter_test() ->
    with_lane(fun(Send,_) ->
        Result=fun(Revs) ->
            Send(publication(<<"Z">>,<<"first">>,1)),_=heard(),
            [Send(publication(<<"A">>,<<"music">>,Rev)) || Rev <- Revs],
            take(),all()
        end,
        [?assertEqual([{<<"A">>,<<"music">>,3}],Result(Revs)) || Revs <- [[1,2,3],[3,2,1],[2,3,1]]]
    end).

%% Messages to one Device are each their own; one too old to matter is dropped.
setup_is_not_merged_but_expires_test() ->
    with_lane(fun(Send,_) ->
        Now=now_ms(),
        Send(publication(<<"Z">>,<<"first">>,1)),_=heard(),
        [Send(record(<<"A">>,<<"seek:music">>,#{},Rev)) || Rev <- [Now-60001,Now-1,Now]],
        take(),
        ?assertEqual([{seek,Now-1},{seek,Now}],all())
    end).

%% A worker that dies while the lane waits for it does not stop the lane.
a_dead_worker_is_not_waited_for_test() ->
    Test=self(),
    Worker=spawn(fun() -> receive {publication,_,_} -> Test ! got end,receive stop -> ok end end),
    true=register(ba_stream_host,Worker),
    {ok,Lane}=swarm_gossip_lane:start_link(ba_stream_lane,ba_stream_host),
    try
        Send=fun(Rev) -> swarm_gossip_lane:send(ba_stream_lane,ba_stream_gossip,publication(<<"A">>,<<"music">>,Rev)) end,
        Send(1),receive got -> ok after 1000 -> error(not_heard) end,
        Send(2),_=sys:get_state(Lane),
        Ref=monitor(process,Worker),exit(Worker,kill),receive {'DOWN',Ref,_,_,_} -> ok end,
        true=register(ba_stream_host,self()),
        Send(3),
        ?assertMatch({<<"A">>,<<"music">>,Rev} when Rev>=2,heard())
    after gen_server:stop(Lane),release(ba_stream_host),flush() end.

%% A record its owner fails on is left; the next one still arrives.
an_owner_that_fails_does_not_stop_the_lane_test() ->
    with_lane(fun(Send,Lane) ->
        Previous=maps:get(level,logger:get_primary_config()),
        logger:set_primary_config(level,none),
        try
            Send(record(<<"A">>,<<"publication:music">>,not_a_map,1)),
            Send(publication(<<"B">>,<<"music">>,1)),
            All=all_after_failure(),
            ?assertEqual([{<<"B">>,<<"music">>,1}],All),
            ?assert(is_process_alive(Lane))
        after logger:set_primary_config(level,Previous) end
    end).
all_after_failure() -> take(),all().

%% Each topic is on one lane, and the rest are on the Device lane.
every_owned_topic_has_its_lane_test() ->
    Id=binary:copy(<<"A">>,32),
    [?assertEqual({Topic,Lane},{Topic,swarm_gossip_owners:lane(Topic)}) || {Topic,Lane} <- [
        {<<"chat:",(binary:copy(<<"A">>,32))/binary>>,swarm_chat_lane},
        {<<"response_setting">>,swarm_session_lane},{<<"session_name">>,swarm_session_lane},{<<"silence:all">>,swarm_session_lane},
        {<<"response">>,swarm_session_lane},{<<"watch_delay">>,swarm_session_lane},{<<"calibration_volume">>,swarm_session_lane},
        {<<"config_request:volume">>,swarm_session_lane},
        {<<"publication:music">>,ba_stream_lane},{<<"listen:music">>,ba_stream_lane},{<<"rating">>,ba_stream_lane},
        {<<"collect_request:",Id/binary>>,swarm_graph_lane},{<<"collect_answer:",Id/binary,":0">>,swarm_graph_lane},
        {<<"watch_graph:",Id/binary>>,swarm_graph_lane},{<<"playback_step">>,ba_playback_lane},
        {<<"privileges">>,swarm_session_lane},{<<"wish:on_air">>,swarm_session_lane},{<<"privilege:grant">>,swarm_session_lane},
        {<<"wish:response_setting">>,swarm_session_lane},
        {<<"answer:",Id/binary,":0">>,swarm_gossip},
        {<<"ban">>,swarm_gossip},{<<"path">>,swarm_gossip},{<<"neighbour">>,swarm_gossip},{<<"here">>,swarm_gossip}]].

%% Private reads go by what they are about: a history to the Graph lane, the
%% Device's own state to the Device lane, met at once in the caller's process.
reads_go_by_their_subject_test() ->
    Topic= <<"request:",(binary:copy(<<"A">>,32))/binary>>,
    Lane=fun(Read) -> swarm_requests:gossip_lane(#{topic => Topic,value => Read#{<<"kind">> => <<"read">>}}) end,
    [?assertEqual(swarm_graph_lane,Lane(#{<<"read">> => R})) || R <- [<<"joins">>,<<"streams">>,<<"levels">>]],
    [?assertEqual(swarm_gossip,Lane(#{<<"read">> => R})) || R <- [<<"state">>,<<"capabilities">>,<<"inspect">>]],
    ?assertNot(lists:keymember(swarm_gossip,1,swarm_gossip_owners:lanes())),
    Read=fun(R) -> #{author => <<"A">>,subject => <<"B">>,topic => Topic,revision => erlang:system_time(millisecond),
        value => #{<<"kind">> => <<"read">>,<<"id">> => <<"I">>,<<"read">> => R}} end,
    true=register(swarm_graph_lane,self()),
    try
        ok=swarm_gossip_owners:deliver(Read(<<"joins">>)),
        receive {gossip,swarm_requests,{delivered,#{value := #{<<"read">> := <<"joins">>}}}} -> ok after 0 -> error(not_on_graph) end,
        true=unregister(swarm_graph_lane),true=register(swarm_reads,self()),
        ok=swarm_gossip_owners:deliver((Read(none))#{topic := <<"answer:",(binary:copy(<<"A">>,32))/binary,":3">>,value := block}),
        receive {'$gen_cast',{block,<<"A">>,_,3,block}} -> ok after 0 -> error(answer_waited) end
    after lists:foreach(fun release/1,[swarm_graph_lane,swarm_reads]) end.

release(Name) -> try unregister(Name) catch error:badarg -> true end.
