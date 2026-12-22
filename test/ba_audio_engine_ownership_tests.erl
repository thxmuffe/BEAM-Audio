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
    {ok,PubSub}=pg:start_link(ba_published_state),unlink(PubSub),
    Key=ba_audio_connection_stats,
    {ok,Graph}=ba_local_graph:start_link(),
    _=ba_published_state:open(Key),
    try
        Port=make_ref(),S=#{port => Port,owner => undefined},
        E=#{event => <<"connection_snapshot">>,connections => [#{conn => 7}],audio => #{packets => 12}},
        {noreply,#{port := Port,owner := undefined}}=ba_audio_engine:handle_info({Port,{data,term_to_binary(E)}},S),
        ?assertMatch({ok,#{value := #{engine := _,connections := [#{conn := 7}],audio := #{packets := 12}}}},
                     ba_published_state:read(Key))
    after gen_server:stop(Graph),gen_server:stop(PubSub) end.

late_share_covers_only_the_time_since_the_last_push_test() ->
    {ok,PubSub}=pg:start_link(ba_published_state),unlink(PubSub),
    Key=ba_audio_connection_stats,
    {ok,Graph}=ba_local_graph:start_link(),
    _=ba_published_state:open(Key),
    try
        Port=make_ref(),
        Push=fun({Late,Packets,Share},S) ->
            E=#{event => <<"connection_snapshot">>,connections => [],
                audio => #{speakers => [#{ssrc => 7,late => Late,packets => Packets}]}},
            {noreply,Next}=ba_audio_engine:handle_info({Port,{data,term_to_binary(E)}},S),
            {ok,#{value := #{audio := #{speakers := [Row]}}}}=ba_published_state:read(Key),
            ?assertEqual(Share,maps:get(late_share,Row)),Next
        end,
        %% All late, recovered, partly late, no packets, then a restarted player.
        lists:foldl(Push,#{port => Port,owner => undefined},
                    [{5000,0,100},{5000,100,0},{5025,175,25},{5025,175,0},{0,90,0}])
    after gen_server:stop(Graph),gen_server:stop(PubSub) end.

session_events_follow_context_even_with_identical_stream_ids_test() ->
    Parent=self(),
    Other=spawn_link(fun() ->
        receive {_,{audio_event,E}} -> Parent ! {other,E} end
    end),
    Port=make_ref(),
    S=#{clients => #{self() => {make_ref(),11},Other => {make_ref(),22}},port => Port},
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
