-module(ba_device_handler_speaker_tests).
-include_lib("eunit/include/eunit.hrl").
%% Without the audio automation Worker nothing subscribes or plays (e.g. an
%% Inspector); the speaker must say so rather than look idle-but-ready.

speaker_without_worker_test() ->
    ba_test_consent:with(#{speaker => true},fun() ->
        ?assertMatch(#{state := unsupported,error := <<_/binary>>},ba_device_handler:no_worker_speaker())
    end),
    ?assertEqual(#{state => unsupported},ba_device_handler:no_worker_speaker()).
