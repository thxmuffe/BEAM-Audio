-module(ba_audio_engine_ownership_tests).
-include_lib("eunit/include/eunit.hrl").

%% No native media/hardware: exercise the native control-event boundary.
standalone_snapshots_reach_their_owner_without_a_session_publication_test() ->
    Parent=self(),
    Engines=[spawn_monitor(fun() ->
        Port=make_ref(),
        S=#{port => Port,owner => Parent,listeners => #{}},
        E=#{event => <<"connection_snapshot">>,connections => [],audio => #{packets => N}},
        {noreply,S}=ba_audio_engine:handle_info({Port,{data,term_to_binary(E)}},S)
    end) || N <- [1,2]],
    [begin
        receive {ba_audio_engine,Pid,#{audio := #{packets := N}}} when N=:=1;N=:=2 -> ok
        after 1000 -> error(no_standalone_snapshot) end,
        receive {'DOWN',Ref,process,Pid,normal} -> ok after 1000 -> error(engine_failed) end
    end || {Pid,Ref} <- Engines],
    ?assertEqual(undefined,ets:whereis(ba_audio_connection_stats)).

session_engine_still_publishes_its_statistics_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),unlink(PubSub),
    Key=ba_audio_connection_stats,
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(Key),
    try
        Port=make_ref(),S=#{port => Port,owner => undefined},
        E=#{event => <<"connection_snapshot">>,connections => [#{conn => 7}],audio => #{packets => 12}},
        {noreply,#{port := Port,owner := undefined}}=ba_audio_engine:handle_info({Port,{data,term_to_binary(E)}},S),
        ?assertMatch({ok,#{value := #{engine := _,connections := [#{conn := 7}],audio := #{packets := 12}}}},
                     swarm_published_state:read(Key))
    after gen_server:stop(Graph),gen_server:stop(PubSub) end.

late_share_covers_only_the_time_since_the_last_push_test() ->
    {ok,PubSub}=pg:start_link(swarm_published_state),unlink(PubSub),
    Key=ba_audio_connection_stats,
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(Key),
    try
        Port=make_ref(),
        Push=fun({Late,Packets,Share},S) ->
            E=#{event => <<"connection_snapshot">>,connections => [],
                audio => #{speakers => [#{ssrc => 7,late => Late,packets => Packets}]}},
            {noreply,Next}=ba_audio_engine:handle_info({Port,{data,term_to_binary(E)}},S),
            {ok,#{value := #{audio := #{speakers := [Row]}}}}=swarm_published_state:read(Key),
            ?assertEqual(Share,maps:get(late_share,Row)),Next
        end,
        %% All late, recovered, partly late, no packets, then a restarted player.
        lists:foldl(Push,#{port => Port,owner => undefined},
                    [{5000,0,100},{5000,100,0},{5025,175,25},{5025,175,0},{0,90,0}])
    after gen_server:stop(Graph),gen_server:stop(PubSub) end.

%% The speaker chosen on this Device reaches the engine when it says hello and
%% whenever outputs change; a refusal is tried again.
chosen_speaker_reaches_the_engine_test() ->
    Mine=#{id => 0,context => 0,op => choose_output,output => <<"hdmi-1">>},
    {ok,Listen}=gen_tcp:listen(0,[binary,{packet,4},{ip,{127,0,0,1}},{active,false}]),
    {ok,TcpPort}=inet:port(Listen),
    {ok,Port}=gen_tcp:connect({127,0,0,1},TcpPort,[binary,{packet,4},{active,false}]),
    {ok,Engine}=gen_tcp:accept(Listen),
    Sent=fun() -> {ok,B}=gen_tcp:recv(Engine,0,1000),binary_to_term(B) end,
    Get=fun(E) -> ba_audio_device:handle_info({tcp,Port,term_to_binary(E)},#{kind => loopback,port => Port,clients => #{self() => {make_ref(),5,default}}}) end,
    ets:new(swarm_settings,[named_table,public]),
    ets:insert(swarm_settings,{speaker_output,<<"hdmi-1">>}),
    try
        {noreply,_}=Get(#{op => <<"hello">>,event => <<"ok">>,context => 5}),
        ?assertEqual(Mine,Sent()),
        receive {_,{audio_event,#{op := <<"hello">>}}} -> ok after 0 -> error(hello_not_delivered) end,
        {noreply,_}=Get(#{event => <<"outputs_changed">>}),
        ?assertEqual(Mine,Sent()),
        %% The first default is only learned; a changed one replaces the choice.
        Reply=fun(D,S) -> ba_audio_device:handle_info({tcp,Port,term_to_binary(#{op => <<"choose_output">>,event => <<"ok">>,context => 0,default => D})},S) end,
        {noreply,S1}=Reply(<<"desk">>,#{kind => loopback,port => Port,clients => #{}}),
        {noreply,S1}=Reply(<<"desk">>,S1),{noreply,S1}=Reply(<<>>,S1),
        ?assertEqual({error,timeout},gen_tcp:recv(Engine,0,50)),
        {noreply,_}=Reply(<<"tv">>,S1),
        ?assertEqual(Mine#{output := <<>>},Sent()),
        {noreply,_}=Get(#{op => <<"choose_output">>,event => <<"error">>,error => <<"busy">>,context => 0}),
        receive choose_speaker -> ok after 1500 -> error(not_tried_again) end
    after ets:delete(swarm_settings) end,
    [gen_tcp:close(X) || X <- [Port,Engine,Listen]].

session_events_follow_context_even_with_identical_stream_ids_test() ->
    Parent=self(),
    Other=spawn_link(fun() ->
        receive {_,{audio_event,E}} -> Parent ! {other,E} end
    end),
    Port=make_ref(),
    S=#{clients => #{self() => {make_ref(),11,default},Other => {make_ref(),22,default}},port => Port},
    Event=#{event => <<"input_stalled">>,ssrc => 42,conn => 7},
    Deliver=fun(E) ->
        {noreply,S}=ba_audio_device:handle_info({Port,{data,term_to_binary(E)}},S)
    end,
    Deliver(Event#{context => 33}),  % closed Session
    Deliver(Event#{context => 22}),
    Deliver(Event#{context => 11}),
    receive {other,Event} -> ok after 1000 -> error(other_event_missing) end,
    receive {_,{audio_event,Event}} -> ok after 1000 -> error(event_missing) end,
    receive {_,{audio_event,_}} -> error(event_leak) after 0 -> ok end.

%% One computer, one press: only the Device attached longest follows the keys.
volume_key_reaches_one_device_test() ->
    Other={device,self(),none},
    Silent=spawn(fun() -> receive stop -> ok end end),
    Port=make_ref(),
    S=#{kind => loopback,port => Port,clients => #{self() => {make_ref(),1,default},Silent => {make_ref(),2,Other}}},
    {noreply,S}=ba_audio_device:handle_info({tcp,Port,term_to_binary(#{event => <<"volume_key">>,step => 1})},S),
    ?assert(receive {_,{audio_event,#{step := 1}}} -> true after 0 -> false end),
    ?assertEqual({messages,[]},process_info(Silent,messages)),
    Silent ! stop.
