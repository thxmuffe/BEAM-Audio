-module(swarm_collection_tests).
-include_lib("eunit/include/eunit.hrl").

device_names_without_an_audio_handler_test() ->
    Old=os:getenv("BA_IDENTITY_SEED"),
    {ok,Graph}=swarm_local_graph:start_link(),
    {ok,PubSub}=pg:start_link(swarm_published_state),
    try
        os:putenv("BA_IDENTITY_SEED",binary_to_list(swarm_hex:random(32))),
        Expected=fun(Id) -> #{<<"name">> => swarm_device_label:local(Id)} end,
        ?assertEqual(Expected(swarm_authentication:device_id()),swarm_collection:local_value(devices)),
        Instance=swarm_hex:random(16),
        ok=swarm_published_state:open(swarm_label_instance),
        ok=swarm_published_state:publish(swarm_label_instance,Instance),
        ?assertEqual(Expected(Instance),swarm_collection:local_value(devices)),
        swarm_session_scope:run(<<"other">>,fun() ->
            ?assertEqual(Expected(swarm_authentication:device_id()),swarm_collection:local_value(devices))
        end)
    after
        case Old of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",Old) end,
        gen_server:stop(Graph),gen_server:stop(PubSub)
    end.

%% A request with a 500-Device limit finishes at 500 reports; later Devices are ignored and the
%% asker gets its answer at once, instead of waiting for (and holding) a million.
session_wide_requests_keep_only_the_first_500_answers_test() ->
    Id= <<"REQUEST">>,Expires=erlang:system_time(millisecond)+60000,
    Self=binary:copy(<<"0">>,64),Tag=make_ref(),
    Timer=erlang:start_timer(60000,self(),idle),Max=erlang:start_timer(60000,self(),deadline),
    C=#{from => {self(),Tag},kind => devices,limit => 500,rows => #{Self => #{id => Self,name => <<"self">>}},
        blocks => #{},timer => Timer,max => Max,idle => 2000,
        deadline => erlang:monotonic_time(millisecond)+60000,expires => Expires},
    Answer=fun(N,State) ->
        Author=binary:encode_hex(<<N:256>>),
        {noreply,Next}=swarm_collection:handle_cast({answer,Author,Id,#{<<"name">> => <<"d">>,<<"expires_ms">> => Expires}},State),
        Next
    end,
    Final=lists:foldl(Answer,#{Id => C},lists:seq(1,2000)),
    receive {Tag,{ok,Rows}} -> ?assertEqual(500,length(Rows)) after 1000 -> error(no_reply) end,
    ?assertNot(maps:is_key(Id,Final)).

partial_reads_the_newest_running_collection_of_a_kind_test() ->
    Row=fun(Id) -> #{id => Id} end,
    Running=#{<<"a">> => #{kind => monitor_graph,deadline => 10,rows => #{<<"x">> => Row(<<"x">>)}},
              <<"b">> => #{kind => monitor_graph,deadline => 20,rows => #{<<"x">> => Row(<<"x">>),<<"y">> => Row(<<"y">>)}},
              <<"c">> => #{kind => devices,deadline => 5,rows => #{<<"z">> => Row(<<"z">>)}}},
    ?assertEqual([Row(<<"x">>),Row(<<"y">>)],swarm_collection:newest(monitor_graph,Running)),
    ?assertEqual([Row(<<"z">>)],swarm_collection:newest(devices,Running)),
    ?assertEqual([],swarm_collection:newest(monitor_graph,#{})).

caller_exit_discards_collection_and_cancels_timers_test() ->
    Caller=spawn(fun() -> receive stop -> ok end end),Ref=monitor(process,Caller),
    Idle=erlang:start_timer(60000,self(),idle),Max=erlang:start_timer(60000,self(),max),
    C=#{monitor => Ref,timer => Idle,max => Max,token => make_ref()},
    exit(Caller,kill),
    Down=receive {'DOWN',Ref,process,Caller,_}=D -> D after 1000 -> error(no_down) end,
    ?assertEqual({noreply,#{}},swarm_collection:handle_info(Down,#{<<"abandoned">> => C})),
    ?assertEqual(false,erlang:read_timer(Idle)),?assertEqual(false,erlang:read_timer(Max)),
    ?assertEqual({noreply,#{}},swarm_collection:handle_info({timeout,Max,{deadline,<<"abandoned">>}},#{})).

cancel_one_collection_preserves_other_readers_test() ->
    Token=make_ref(),Ref=monitor(process,self()),
    Idle=erlang:start_timer(60000,self(),idle),Max=erlang:start_timer(60000,self(),max),
    Other=#{token => make_ref()},
    C=#{token => Token,monitor => Ref,timer => Idle,max => Max},
    ?assertEqual({noreply,#{<<"other">> => Other}},
        swarm_collection:handle_cast({cancel,Token},#{<<"cancelled">> => C,<<"other">> => Other})),
    ?assertEqual(false,erlang:read_timer(Idle)),?assertEqual(false,erlang:read_timer(Max)).

%% A small Session answers at once; a large one spreads out, but always within
%% half the time left.
answers_spread_with_the_size_of_the_session_test() ->
    Spread=fun swarm_collection:spread/3,
    ?assert(Spread(monitor_graph,3,10000)<50),
    ?assert(Spread(monitor_graph,100,10000)>500),
    ?assert(Spread(devices,100,10000)<Spread(monitor_graph,100,10000)),
    ?assertEqual(5000,Spread(monitor_graph,100000,10000)),
    ?assertEqual(0,Spread(monitor_graph,100,-1)).
