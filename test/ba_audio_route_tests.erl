-module(ba_audio_route_tests).
-include_lib("eunit/include/eunit.hrl").

%% ICE must receive the configured hostname, including when this process has
%% no DNS answer. The library resolves it on the network used by its socket.
%% TURN relays come from Reception with credentials that expire.
ice_server_names_reach_library_test() ->
    Old=application:get_env(ba_device,direct_stun_urls),
    Owned=turn_table(),
    try
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example.invalid:19302">>]),
        Later=erlang:system_time(second)+600,
        ok=ba_reception_sup:turn(<<"test">>,
            [#{host => <<"turn.example.invalid">>,port => 3478,username => <<"user">>,password => <<"secret">>,expires => Later},
             #{host => <<"old.example.invalid">>,port => 3478,username => <<"u">>,password => <<"p">>,expires => Later-1200}]),
        ?assertEqual(#{stun => [<<"stun.example.invalid">>,19302],
            turn => [[<<"turn.example.invalid">>,3478,<<"user">>,<<"secret">>]]},ba_audio_route:ice_config()),
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example.invalid">>]),
        ?assertEqual([<<"stun.example.invalid">>,3478],maps:get(stun,ba_audio_route:ice_config())),
        application:set_env(ba_device,direct_stun_urls,[]),
        ets:delete(ba_turn,<<"test">>),
        ?assertEqual(#{stun => undefined,turn => []},ba_audio_route:ice_config())
    after
        ets:delete(ba_turn,<<"test">>),
        [ets:delete(ba_turn) || Owned],
        case Old of {ok,V} -> application:set_env(ba_device,direct_stun_urls,V);
            undefined -> application:unset_env(ba_device,direct_stun_urls) end
    end.

%% The table ba_reception_sup owns, or a temporary one when it is not running.
turn_table() ->
    case ets:whereis(ba_turn) of
        undefined -> ets:new(ba_turn,[named_table,public,set]),true;
        _ -> false
    end.
