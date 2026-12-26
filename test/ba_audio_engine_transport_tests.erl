-module(ba_audio_engine_transport_tests).
-include_lib("eunit/include/eunit.hrl").

%% No devices or native processes: exercise endpoint selection and the same
%% hello command over the two control transports.
extension_endpoint_lifecycle_test() ->
    Path=filename:join("/tmp","ba-engine-endpoint-"++integer_to_list(erlang:unique_integer([positive]))),
    Names=["BA_AUDIO_ENGINE_PORT","BA_AUDIO_ENGINE_BROADCAST_ENDPOINT"],
    Saved=[{N,os:getenv(N)} || N <- Names],
    Token=binary:copy(<<"a">>,64),
    try
        os:putenv("BA_AUDIO_ENGINE_PORT","12345"),
        os:putenv("BA_AUDIO_ENGINE_BROADCAST_ENDPOINT",Path),
        ?assertEqual({loopback,12345},ba_audio_engine_transport:target()),
        Now=erlang:system_time(millisecond),
        Endpoint=#{<<"port">> => 23456,<<"token">> => Token,<<"instance">> => <<"broadcast-1">>,<<"expires_ms">> => Now+5000},
        ok=file:write_file(Path,json:encode(Endpoint)),
        Target=ba_audio_engine_transport:target(),
        ?assertEqual({broadcast,23456,Token,<<"broadcast-1">>},Target),
        ?assertEqual(#{op => hello,token => Token},ba_audio_engine_transport:hello(Target)),
        ok=file:write_file(Path,json:encode(Endpoint#{<<"expires_ms">> := Now-1})),
        ?assertEqual({loopback,12345},ba_audio_engine_transport:target()),
        ok=file:write_file(Path,json:encode(Endpoint#{<<"port">> := 70000})),
        ?assertEqual({loopback,12345},ba_audio_engine_transport:target()),
        ok=file:write_file(Path,<<"broken json">>),
        ?assertEqual({loopback,12345},ba_audio_engine_transport:target()),
        ok=file:delete(Path),
        ?assertEqual({loopback,12345},ba_audio_engine_transport:target()),
        ?assertEqual(#{op => hello},ba_audio_engine_transport:hello({loopback,12345}))
    after
        file:delete(Path),
        [case V of false -> os:unsetenv(N);_ -> os:putenv(N,V) end || {N,V} <- Saved]
    end.

windows_capture_environment_test() ->
    ?assertEqual([],ba_audio_engine_transport:windows_capture_environment(false)),
    ?assertEqual([{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","process"}]}],
        ba_audio_engine_transport:windows_capture_environment("process")),
    ?assertEqual([{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","process"}]}],
        ba_audio_engine_transport:windows_capture_environment(process)),
    ?assertEqual([{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","cable"}]}],
        ba_audio_engine_transport:windows_capture_environment("cable")),
    ?assertError({invalid_windows_system_capture,"loopback"},
        ba_audio_engine_transport:windows_capture_environment("loopback")).
