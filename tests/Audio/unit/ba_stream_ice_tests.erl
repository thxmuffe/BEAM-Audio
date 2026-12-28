-module(ba_stream_ice_tests).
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
        ok=swarm_reception_sup:turn(<<"test">>,
            [#{host => <<"turn.example.invalid">>,port => 3478,username => <<"user">>,password => <<"secret">>,expires => Later},
             #{host => <<"old.example.invalid">>,port => 3478,username => <<"u">>,password => <<"p">>,expires => Later-1200}]),
        %% A relay is offered only to a Peer an earlier connection failed with.
        ?assertEqual([],maps:get(turn,ba_stream_ice:ice_config(<<"peer">>))),
        ok=swarm_reception_sup:relay_needed(<<"peer">>),
        ?assertEqual(#{stun => [<<"stun.example.invalid">>,19302],
            turn => [[<<"turn.example.invalid">>,3478,<<"user">>,<<"secret">>]]},ba_stream_ice:ice_config(<<"peer">>)),
        application:set_env(ba_device,direct_stun_urls,[<<"stun:stun.example.invalid">>]),
        ?assertEqual([<<"stun.example.invalid">>,3478],maps:get(stun,ba_stream_ice:ice_config(<<"peer">>))),
        application:set_env(ba_device,direct_stun_urls,[]),
        ets:delete(swarm_turn,<<"test">>),
        ?assertEqual(#{stun => undefined,turn => []},ba_stream_ice:ice_config(<<"peer">>))
    after
        ets:delete(swarm_turn,<<"test">>),ets:delete(swarm_turn_need,<<"peer">>),
        [begin ets:delete(swarm_turn),ets:delete(swarm_turn_need) end || Owned],
        case Old of {ok,V} -> application:set_env(ba_device,direct_stun_urls,V);
            undefined -> application:unset_env(ba_device,direct_stun_urls) end
    end.

%% A tunnel appearing (Xcode pairing, a VPN) is not a network change.
tunnels_are_not_part_of_the_network_test() ->
    Lan=[{"en0",[{flags,[up,broadcast,running,multicast]},{addr,{192,168,1,137}},{addr,{16#fd00,0,0,0,0,0,0,1}}]}],
    Tunnel={"utun5",[{flags,[up,pointtopoint,running,multicast]},{addr,{16#fddc,16#3cac,16#730,0,0,0,0,2}}]},
    ?assertEqual([{192,168,1,137},{16#fd00,0,0,0,0,0,0,1}],ba_stream_ice:addresses(Lan)),
    ?assertEqual(ba_stream_ice:addresses(Lan),ba_stream_ice:addresses(Lan++[Tunnel])),
    ?assertEqual([],ba_stream_ice:addresses([{"en1",[{flags,[up,broadcast,multicast]},{addr,{10,0,0,2}}]}])).

%% The table swarm_reception_sup owns, or a temporary one when it is not running.
turn_table() ->
    case ets:whereis(swarm_turn) of
        undefined -> ets:new(swarm_turn,[named_table,public,set]),ets:new(swarm_turn_need,[named_table,public,set]),true;
        _ -> false
    end.

%% A TURN server may pad channel data to four bytes, as Cloudflare's does
%% (scripts/place-elixir-runtime.py corrects ex_turn, which dropped it).
padded_channel_data_test() ->
    Peer={{192,0,2,1},4000},Server={192,0,2,2},
    {ok,Uri}='Elixir.ExSTUN.URI':parse(<<"turn:192.0.2.2:3478?transport=udp">>),
    {ok,New}='Elixir.ExTURN.Client':new(Uri,<<"u">>,<<"p">>),
    Client=New#{turn_ip := Server,turn_port := 3478,state := allocated,channel_addr := #{16#4000 => Peer}},
    [?assertMatch({data,Peer,<<"hello">>,_},'Elixir.ExTURN.Client':handle_message(Client,
        {socket_data,Server,3478,<<16#4000:16,5:16,"hello",Padding/binary>>})) || Padding <- [<<>>,<<0,0,0>>]].
