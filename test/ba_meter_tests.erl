-module(ba_meter_tests).
-include_lib("eunit/include/eunit.hrl").

level(Age) ->
    #{peak_db => -12.0,rms_db => -15.0,meter_age_ms => Age,volume_pct => 63,output => #{name => <<"USB">>}}.

signal_counts_for_one_second_test() ->
    Knob=#{<<"volume_pct">> => 63,<<"output_name">> => <<"USB">>},
    Fresh=ba_meter:from_level(speaker,level(400),600),
    ?assertEqual(Knob#{<<"peak_db">> => -12.0,<<"rms_db">> => -15.0,<<"meter_age_ms">> => 1000,
                       <<"meter_stage">> => <<"output_submitted">>},Fresh),
    ?assertEqual(Fresh,ba_meter:age(Fresh,0)),
    ?assertEqual(Knob,ba_meter:age(Fresh,1)),
    ?assertEqual(Knob,ba_meter:from_level(speaker,level(400),601)),
    ?assertNot(ba_meter:fresh(-1)).

only_the_speaker_names_its_output_and_never_to_others_test() ->
    Capture=ba_meter:from_level(broadcast,level(0),0),
    ?assertMatch(#{<<"meter_stage">> := <<"capture">>},Capture),
    ?assertNot(is_map_key(<<"output_name">>,Capture)),
    ?assertNot(is_map_key(<<"output_name">>,ba_meter:reported(ba_meter:from_level(speaker,level(0),0)))).

nothing_known_is_empty_test() ->
    ?assertEqual(#{},ba_meter:from_level(speaker,#{},0)),
    ?assertEqual(#{},ba_meter:age(#{},0)).
