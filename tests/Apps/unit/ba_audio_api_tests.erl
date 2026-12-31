-module(ba_audio_api_tests).
-include_lib("eunit/include/eunit.hrl").

%% Invalid audio submissions still acknowledge the request without building
%% a Device snapshot or starting a worker.
audio_ack_test() ->
    R=#{<<"method">> => <<"audio_control">>,<<"request_id">> => <<"test">>},
    ?assertEqual(#{<<"request_id">> => <<"test">>,<<"error">> => <<"invalid_audio_control">>},
                 device_api:request(R)).

readiness_needs_real_work_and_fresh_progress_test() ->
    Base=#{session => #{state => authorized},consent => #{speaker => true,microphone => false,broadcast => true,inspect => true},
        clock => #{state => synchronized,offset_policy => #{ready => true}},
        handler => #{audio => #{broadcast => #{state => starting}}},audio => #{}},
    ?assertNot(maps:get(ready,ba_audio_api:readiness(Base))),
    Active=Base#{handler := #{audio => #{broadcast => #{state => running,blocks => 4}}},
        audio := #{subscriptions => #{one => #{state => active,playing => true,mix_ready => true,
            transport => #{stats => #{packets => 8}}}}}},
    ?assert(maps:get(ready,ba_audio_api:readiness(Active))),
    ?assert(maps:get('audio-flowing',ba_audio_api:readiness(Active,#{<<"broadcast">> => 3,<<"speaker">> => 7}))),
    ?assertNot(maps:get('audio-flowing',ba_audio_api:readiness(Active,#{<<"broadcast">> => 4,<<"speaker">> => 8}))),
    NoSink=Active#{audio := #{subscriptions => #{one => #{state => active,playing => true,mix_ready => false,
        transport => #{stats => #{packets => 8}}}}}},
    ?assertNot(maps:get('audio-flowing',ba_audio_api:readiness(NoSink,#{}))),
    ?assertNot(maps:get(ready,ba_audio_api:readiness(Active#{clock := #{state => holdover}}))).
