-module(ba_cli_monitor_tests).
-include_lib("eunit/include/eunit.hrl").

streams_are_flat_open_pairs_with_distinct_audio_streams_test() ->
    Edge=#{<<"provider">> => <<"a">>,<<"listener">> => <<"b">>,<<"open">> => true,
           <<"provider_endpoint">> => #{<<"ssrc">> => 123}},
    Graph=#{<<"stream_graph">> => #{<<"edges">> => [Edge,Edge#{<<"attempt">> => <<"replacement">>},
        Edge#{<<"open">> := false},Edge#{<<"provider_endpoint">> := null},
        Edge#{<<"provider_endpoint">> := #{<<"ssrc">> => 456},<<"held">> => true}]}},
    ?assertEqual([#{provider => <<"a">>,receiver => <<"b">>,ssrc => 123},
                  #{provider => <<"a">>,receiver => <<"b">>,ssrc => 456}],ba_cli_monitor:streams(Graph)).
