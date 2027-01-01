-module(ba_view_stream_tests).
-include_lib("eunit/include/eunit.hrl").

%% Chat reaches the page as additions: the first look sends what is there,
%% later looks only new lines and the ids of lines that left the history.
chat_goes_to_the_page_as_additions_test() ->
    Self=self(),Send=fun(E) -> Self ! E end,
    M=fun(Id) -> #{<<"id">> => Id,<<"sender">> => <<"S">>,<<"time">> => 1,<<"text">> => Id} end,
    S1=ba_view_stream:chat(Send,<<"tab">>,[M(<<"a">>),M(<<"b">>)],#{}),
    ?assertMatch(#{<<"type">> := <<"chat">>,<<"add">> := [#{<<"id">> := <<"a">>},#{<<"id">> := <<"b">>}],<<"remove">> := []},event()),
    ?assertEqual(S1,ba_view_stream:chat(Send,<<"tab">>,[M(<<"a">>),M(<<"b">>)],S1)),
    ?assertEqual(none,event()),
    _=ba_view_stream:chat(Send,<<"tab">>,[M(<<"b">>),M(<<"c">>)],S1),
    ?assertMatch(#{<<"add">> := [#{<<"id">> := <<"c">>}],<<"remove">> := [<<"a">>]},event()).
event() -> receive {event,Body} -> json:decode(Body) after 0 -> none end.

%% Re-selecting Automatic can leave the value unchanged. The page needs the
%% new setting revision to confirm it, while measurement-only updates stay quiet.
response_time_revision_reaches_page_test() ->
    Policy=#{<<"offset_ms">> => 1500,<<"automatic">> => true,<<"ready">> => true,
             <<"revision">> => 100,<<"measured_ms">> => 70},
    View=fun(P) -> ba_view_stream:view(#{<<"clock">> => #{<<"offset_policy">> => P}}) end,
    First=View(Policy),
    ?assertMatch(#{<<"clock">> := #{<<"offset_policy">> := #{<<"revision">> := 100}}},First),
    ?assertEqual(First,View(Policy#{<<"measured_ms">> := 80})),
    Next=View(Policy#{<<"revision">> := 101}),
    ?assertNotEqual(First,Next),
    ?assertMatch(#{<<"clock">> := #{<<"offset_policy">> := #{<<"revision">> := 101}}},Next).

%% A stream starts and reacts to a new setting even if the command router
%% and configuration owner cannot answer synchronous requests at all.
view_stream_reads_published_state_test() ->
    Keys=["BA_STATE_DIR","BA_IDENTITY_SEED"],
    Env=[{K,os:getenv(K)} || K <- Keys],
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ba-view-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    {ok,_}=beamaudio:start_clean(Dir),
    try view_stream_reads_with_owners_suspended()
    after
        application:stop(ba_device),
        application:stop(swarm),
        [case Value of false -> os:unsetenv(K);_ -> os:putenv(K,Value) end || {K,Value} <- Env],
        file:del_dir_r(Dir)
    end.

view_stream_reads_with_owners_suspended() ->
    #{sessions := [#{id := Id}|_]}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    Self=self(),
    ok=sys:suspend(swarm_sessions),
    ok=sys:suspend(swarm_device_config),
    Stream=spawn(fun() -> ba_view_stream:run(fun(Event) -> Self ! Event end) end),
    try
        ?assertMatch(#{<<"type">> := <<"sessions">>},await_view(<<"sessions">>)),
        ?assertMatch(#{<<"session_id">> := Id},await_view(<<"session">>)),
        Current=swarm_settings:get(mic_live,false),
        ok=swarm_settings:put(mic_live,not Current),
        ?assertMatch(#{<<"snapshot">> := #{<<"live">> := #{<<"microphone">> := Updated}}}
            when Updated=/=Current,await_view(<<"session">>)),
        %% Every measurement arrives, also when two come together.
        swarm_session_scope:run(Id,fun() -> [swarm_published_state:notify(ba_delay_view,Ms) || Ms <- [41.5,300.0]] end),
        [?assertMatch(#{<<"session_id">> := Id,<<"ms">> := Ms},await_view(<<"delay">>)) || Ms <- [41.5,300.0]]
    after
        exit(Stream,kill),
        sys:resume(swarm_device_config),
        sys:resume(swarm_sessions)
    end.

await_view(Type) ->
    Deadline=erlang:monotonic_time(millisecond)+1000,
    await_view(Type,Deadline).
await_view(Type,Deadline) ->
    receive
        {event,Body} ->
            case json:decode(Body) of
                #{<<"type">> := Type}=View -> View;
                _ -> await_view(Type,Deadline)
            end
    after max(0,Deadline-erlang:monotonic_time(millisecond)) -> error({view_timeout,Type})
    end.

local_button_readings_test() ->
    Knob=#{<<"volume_pct">> => 63},
    Peak=#{<<"peak_db">> => -20,<<"meter_stage">> => <<"capture">>},
    OutputName = <<"Headphone Jack">>,
    Row=#{<<"meter">> => (maps:merge(Knob,Peak))#{<<"meter_age_ms">> => 50,
                                                   <<"output_name">> => OutputName}},
    Audio=#{<<"speaker">> => Row,<<"microphone">> => Row,<<"broadcast">> => Row},
    View=ba_view_stream:view(#{<<"handler">> => #{<<"audio">> => Audio}}),
    ?assertMatch(#{<<"handler">> := #{<<"audio">> := #{
        <<"speaker">> := #{<<"meter">> := #{<<"volume_pct">> := 63,<<"output_name">> := OutputName}},
        <<"microphone">> := #{<<"meter">> := Knob},
        <<"broadcast">> := #{<<"meter">> := Peak}}}},View).
