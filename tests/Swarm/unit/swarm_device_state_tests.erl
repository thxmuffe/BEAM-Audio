-module(swarm_device_state_tests).
-include_lib("eunit/include/eunit.hrl").

network_without_audio_workers_test() ->
    Old=os:getenv("BA_IDENTITY_SEED"),
    Reception=application:get_env(ba_device,default_reception_url),
    try
        application:set_env(ba_device,default_reception_url,<<"wss://example.invalid/reception">>),
        os:putenv("BA_IDENTITY_SEED",binary_to_list(swarm_hex:random(32))),
        Self=swarm_authentication:device_id(),Other=swarm_hex:random(32),
        Session=#{state => authorized,members => [Self,Other],participants => [Self]},
        Join=#{session => Session,connection => #{state => joined},broadcast => true},
        View=swarm_device_state:network(Join),
        ?assertEqual(#{},maps:with([audio,clock,handler,session_volume,live,consent,broadcast],View)),
        ?assertMatch(#{connected_neighbours := [],session := Session},View),
        Rows=maps:get(devices,View),
        ?assertEqual(#{Self => authorized,Other => disconnected},#{Id => State || #{id := Id,state := State} <- Rows}),
        [?assertEqual(#{},maps:with([rating,playback,has_error,playback_control],R)) || R <- Rows],
        [?assertMatch(#{devices := [],messages := []},swarm_device_state:network(Join#{session := #{state => T}}))
            || T <- [idle,joining,leaving,ending]]
    after
        case Reception of
            undefined -> application:unset_env(ba_device,default_reception_url);
            {ok,URL} -> application:set_env(ba_device,default_reception_url,URL)
        end,
        case Old of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",Old) end
    end.

summary_keeps_only_network_fields_test() ->
    Row=#{<<"neighbours">> => [<<"a">>,<<"b">>],<<"audio">> => #{<<"on_air">> => true},
          <<"build">> => #{<<"version">> => <<"v1">>}},
    ?assertEqual(#{<<"neighbours">> => 2,<<"build">> => <<"v1">>},swarm_device_summary:current(Row)).
