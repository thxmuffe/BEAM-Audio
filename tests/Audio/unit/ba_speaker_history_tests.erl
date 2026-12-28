-module(ba_speaker_history_tests).
-include_lib("eunit/include/eunit.hrl").

shared_id_test() ->
    Mac=ba_speaker_history:shared_id(<<"00-21-3c-65-41-CE:output">>),
    ?assertEqual(16,byte_size(Mac)),
    ?assertEqual(Mac,ba_speaker_history:shared_id(<<"00:21:3C:65:41:CE-tacl">>)),
    ?assertNotEqual(Mac,ba_speaker_history:shared_id(<<"00:21:3C:65:41:CF-tacl">>)),
    [?assertEqual(null,ba_speaker_history:shared_id(Id)) || Id <- [unknown,<<"speaker">>,<<"BuiltInSpeakerDevice">>,
        <<"410C04C2-0000-0000-2E22-0104B5462778">>,<<"{0.0.0.00000000}.{abc}">>]].
