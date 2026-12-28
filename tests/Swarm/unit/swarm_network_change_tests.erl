-module(swarm_network_change_tests).
-include_lib("eunit/include/eunit.hrl").
base() -> #{<<"status">> => <<"satisfied">>,<<"uses">> => <<"wifi">>,<<"ipv4">> => <<"true">>,<<"ipv6">> => <<"false">>,
            <<"addresses">> => <<"en0=192.168.1.10">>,<<"expensive">> => <<"false">>,<<"description">> => <<"wifi generation 1">>}.
event(B,A) -> #{<<"source">> => <<"NWPathMonitor">>,<<"previous">> => B,<<"current">> => A}.
metadata_and_cellular_fallback_do_not_reset_wifi_test() ->
    B=base(),
    ?assertNot(swarm_network_change:reconnect(event(B,B))),
    ?assertNot(swarm_network_change:reconnect(event(B,B#{<<"description">> := <<"wifi generation 2">>}))),
    A=B#{<<"uses">> := <<"wifi,cellular">>,<<"expensive">> := <<"true">>},
    ?assertNot(swarm_network_change:reconnect(event(B,A))),
    ?assertNot(swarm_network_change:reconnect(event(A,B))).
real_transport_changes_reconnect_test() ->
    B=base(),
    [?assert(swarm_network_change:reconnect(event(B,A))) || A <-
        [B#{<<"uses">> := <<"cellular">>},B#{<<"addresses">> := <<"en0=192.168.20.10">>},
         B#{<<"ipv6">> := <<"true">>},B#{<<"status">> := <<"unsatisfied">>}]],
    ?assert(swarm_network_change:reconnect(event(B#{<<"uses">> := <<"ethernet">>},B))),
    [?assertEqual(Changed,swarm_network_change:reconnect((event(B,A))#{<<"source">> := <<"ConnectivityManager">>}))
        || {Changed,A} <- [{false,B},{true,B#{<<"uses">> := <<"cellular">>}}]],
    ?assert(swarm_network_change:reconnect(#{})).
legacy_path_details_do_not_require_new_address_field_test() ->
    B=maps:remove(<<"addresses">>,base()),
    ?assertNot(swarm_network_change:reconnect(event(B,B#{<<"expensive">> := <<"true">>}))),
    ?assert(swarm_network_change:reconnect(event(B,B#{<<"uses">> := <<"cellular">>}))).
