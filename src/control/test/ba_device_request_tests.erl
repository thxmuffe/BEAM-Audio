-module(ba_device_request_tests).
-include_lib("eunit/include/eunit.hrl").

authorize_test() ->
    A = fun(Op,Payload,Perms) -> ba_device_request:authorize(Op,Payload,Perms,0) end,
    ?assertEqual(ok,A(<<"capabilities.read">>,#{},[capabilities_read])),
    ?assertEqual({error,forbidden},A(<<"capabilities.read">>,#{},[stream_read])),
    ?assertEqual({error,forbidden},A(<<"stream.message">>,#{<<"kind">> => <<"subscribe">>},[stream_read])),
    %% Stream kinds other than subscribe need no Session right.
    ?assertEqual(ok,A(<<"stream.message">>,#{<<"kind">> => <<"other">>},[])),
    %% Privileges are not checked (PLAN 4d): any member may ask.
    ?assertEqual(ok,A(<<"session.request">>,#{<<"kind">> => <<"response_request">>,<<"selection">> => 250},[])),
    %% Chat and replies need no right.
    ?assertEqual(ok,A(<<"capabilities.reply">>,#{},[])).

%% Privileges are conventions the sender keeps (PLAN 4d): no request about
%% them is refused for the sender's rights.
session_requests_test() ->
    A = fun(Kind) -> ba_device_request:authorize(<<"session.request">>,#{<<"kind">> => Kind},[],0) end,
    [?assertEqual(ok,A(K)) || K <- [<<"privilege">>,<<"rename_request">>,<<"response_request">>,<<"ended">>]].

%% One-shot playback steps must be fresh; other requests have no age limit.
request_age_test() ->
    Step = #{<<"kind">> => <<"playback_step">>},
    ?assertEqual(ok,ba_device_request:authorize(<<"session.request">>,Step,[stream_subscribe],30000)),
    ?assertEqual({error,forbidden},ba_device_request:authorize(<<"session.request">>,Step,[stream_subscribe],30001)),
    ?assertEqual(ok,ba_device_request:authorize(<<"session.request">>,#{<<"kind">> => <<"ended">>},[end_session],300000)).
