-module(ba_inspection_tests).
-include_lib("eunit/include/eunit.hrl").

read(Q,Peer) -> ba_inspection:answer_read(Q#{<<"read">> => <<"inspect">>},Peer).

logs_require_inspect_for_every_chunk_test() ->
    ba_test_consent:with(#{inspect => false},fun() ->
        Old=os:getenv("BA_STATE_DIR"),
        Dir=filename:join("/tmp","ba-inspection-"++integer_to_list(erlang:unique_integer([positive]))),
        ok=file:make_dir(Dir),os:putenv("BA_STATE_DIR",Dir),
        Path=filename:join(Dir,"runtime.log"),Data=binary:copy(<<"diagnostic line\n">>,1000),
        ok=file:write_file(Path,Data),
        Q=#{<<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 8192},
        try
            ok=swarm_device_config:policy(inspect,no,#{}),
            ?assertEqual({error,refused},read(Q,<<"CLI">>)),
            ?assertEqual({error,refused},ba_inspection:answer_read(#{<<"read">> => <<"capabilities">>,<<"metrics">> => true},<<"CLI">>)),
            ?assertEqual({error,refused},ba_inspection:answer_read(#{<<"read">> => <<"state">>},<<"CLI">>)),
            ok=swarm_device_config:policy(inspect,ask,#{}),
            ?assertEqual({error,waiting_for_approval},read(Q,<<"CLI">>)),
            ?assertEqual({error,waiting_for_approval},ba_inspection:answer_read(#{<<"read">> => <<"capabilities">>,<<"metrics">> => true},<<"CLI">>)),
            ?assertMatch([#{key := inspect,from := <<"CLI">>}],maps:get(requests,swarm_device_config:snapshot())),
            ok=swarm_device_config:answer(inspect,false,#{}),
            ?assertEqual({error,declined},read(Q,<<"CLI">>)),
            ?assertEqual({error,declined},ba_inspection:answer_read(#{<<"read">> => <<"capabilities">>,<<"metrics">> => true},<<"CLI">>)),
            ok=swarm_device_config:policy(inspect,ask,#{}),
            ?assertEqual({error,waiting_for_approval},read(Q,<<"CLI">>)),
            ok=swarm_device_config:answer(inspect,true,#{}),
            {ok,First}=read(Q,<<"CLI">>),
            ?assertEqual(ok,swarm_inspection:validate_reply(First)),
            ?assertEqual(binary:part(Data,0,8192),base64:decode(maps:get(<<"data">>,First))),
            Next=Q#{<<"offset">> := 8192,<<"version">> => maps:get(<<"version">>,First)},
            ok=swarm_device_config:policy(inspect,no,#{}),
            ?assertEqual({error,refused},read(Next,<<"CLI">>)),
            ok=swarm_device_config:policy(inspect,always,#{}),
            {ok,Last}=read(Next,<<"CLI">>),
            ?assert(maps:get(<<"eof">>,Last)),
            ?assertEqual(Data,<<(base64:decode(maps:get(<<"data">>,First)))/binary,
                                (base64:decode(maps:get(<<"data">>,Last)))/binary>>),
            ok=file:rename(Path,Path++".0"),ok=file:write_file(Path,<<"replacement log\n">>),
            ?assertEqual({error,log_rotated},read(Next,<<"CLI">>))
        after file:del_dir_r(Dir),case Old of false -> os:unsetenv("BA_STATE_DIR");_ -> os:putenv("BA_STATE_DIR",Old) end end
    end).

only_bounded_named_log_reads_test() ->
    Q=#{<<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 8192},
    [?assertException(error,_,ba_inspection:validate_request(P)) || P <-
        [Q#{<<"log">> := <<"../identity.seed">>},Q#{<<"log">> := <<"device.config">>},
         Q#{<<"offset">> := -1},Q#{<<"length">> := 8193},Q#{<<"extra">> => true}]].

state_reply_is_bounded_and_excludes_saved_credentials_test() ->
    V=#{<<"device">> => binary:copy(<<"A">>,64),<<"device_name">> => <<"iPhone">>,
        <<"observed_at_ms">> => 1,<<"session">> => #{},<<"devices">> => [],
        <<"direct">> => #{},<<"excluded">> => [],<<"clock">> => #{},<<"audio">> => #{}},
    ?assertEqual(ok,ba_inspection:validate_state(V)),
    ?assertException(error,_,ba_inspection:validate_state(V#{<<"contacts">> => #{}})),
    ?assertException(error,_,ba_inspection:validate_state(V#{<<"device_name">> := binary:copy(<<"a">>,32769)})),
    ?assertException(error,_,ba_inspection:validate_state(V#{<<"devices">> := lists:duplicate(129,#{})})).

%% This Device answers itself; only another one is asked, while time is left.
own_reads_stay_here_test() ->
    Old=os:getenv("BA_IDENTITY_SEED"),
    os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$1)),
    try ba_test_consent:with(#{inspect => false},fun() ->
        {Public,_}=swarm_authentication:identity(),
        Read=#{<<"read">> => <<"levels">>,<<"from_ms">> => 0,<<"to_ms">> => 10},
        ok=swarm_device_config:policy(inspect,no,#{}),
        ?assertEqual({error,refused},swarm_inspection:ask(binary:encode_hex(Public),Read,0)),
        ?assertEqual({error,timeout},swarm_inspection:ask(binary:copy(<<"A">>,64),Read,0)),
        ?assertException(error,_,swarm_inspection:ask(binary:encode_hex(Public),Read#{<<"to_ms">> := -1}))
    end) after case Old of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",Old) end end.
