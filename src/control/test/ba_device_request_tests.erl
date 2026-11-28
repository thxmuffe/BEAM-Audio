-module(ba_device_request_tests).
-include_lib("eunit/include/eunit.hrl").

authorize_test() ->
    A = fun(Op,Payload,Perms) -> ba_device_request:authorize(Op,Payload,Perms,0) end,
    ?assertEqual(ok,A(<<"status.read">>,#{},[status_read])),
    ?assertEqual({error,forbidden},A(<<"status.read">>,#{},[capabilities_read])),
    ?assertEqual({error,forbidden},A(<<"stream.message">>,#{<<"kind">> => <<"subscribe">>},[stream_read])),
    %% Stream kinds other than subscribe need no Session right.
    ?assertEqual(ok,A(<<"stream.message">>,#{<<"kind">> => <<"other">>},[])),
    %% Any member can publish a microphone and ask a grant holder to adjust timing.
    Response = #{<<"kind">> => <<"response_request">>},
    ?assertEqual(ok,A(<<"session.request">>,Response,[stream_publish])),
    ?assertEqual(ok,A(<<"session.request">>,Response,[status_read])),
    ?assertEqual(ok,A(<<"session.request">>,Response,[])),
    Selection=Response#{<<"selection">> => 250},
    ?assertEqual({error,forbidden},A(<<"session.request">>,Selection,[])),
    ?assertEqual(ok,A(<<"session.request">>,Selection,[stream_publish])),
    %% Chat and replies need no right.
    ?assertEqual(ok,A(<<"chat.message">>,#{},[])),
    ?assertEqual(ok,A(<<"status.reply">>,#{},[])).

session_requests_test() ->
    A = fun(Kind,Perms) -> ba_device_request:authorize(<<"session.request">>,#{<<"kind">> => Kind},Perms,0) end,
    ?assertEqual(ok,A(<<"privilege_request">>,[])),
    ?assertEqual(ok,A(<<"privilege_release">>,[])),
    ?assertEqual({error,forbidden},A(<<"rename_request">>,[owner])),
    ?assertEqual(ok,A(<<"rename_request">>,[stream_publish])),
    ?assertEqual({error,forbidden},A(<<"remove_request">>,[owner,stream_publish])),
    ?assertEqual(ok,A(<<"remove_request">>,[end_session])),
    ?assertEqual({error,forbidden},A(<<"ended">>,[owner])),
    ?assertEqual(ok,A(<<"ended">>,[end_session])).

%% One-shot playback steps must be fresh; other requests have no age limit.
request_age_test() ->
    Step = #{<<"kind">> => <<"playback_step">>},
    ?assertEqual(ok,ba_device_request:authorize(<<"session.request">>,Step,[stream_subscribe],30000)),
    ?assertEqual({error,forbidden},ba_device_request:authorize(<<"session.request">>,Step,[stream_subscribe],30001)),
    ?assertEqual(ok,ba_device_request:authorize(<<"session.request">>,#{<<"kind">> => <<"ended">>},[end_session],300000)).
