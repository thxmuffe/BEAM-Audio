-module(ba_requests_tests).
-include_lib("eunit/include/eunit.hrl").

%% Only reads are addressed requests now; wishes, answers, kicks and playback
%% control are gossip records (ba_gossip topics).
only_reads_are_requests_test() ->
    [?assertError(_,ba_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"ended">>},
        #{<<"kind">> => <<"privilege">>,<<"privilege">> => <<"on_air">>,<<"held">> => true},
        #{<<"kind">> => <<"rename_request">>,<<"name">> => <<"Living room">>},
        #{<<"kind">> => <<"unknown">>}]].

%% A read names what it reads (ba_reads); a log read is a bounded chunk.
reads_are_capabilities_or_bounded_log_chunks_test() ->
    Id=binary:copy(<<"A">>,32),
    ?assertEqual(ok,ba_requests:valid(#{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => true})),
    ?assertEqual(ok,ba_requests:valid(#{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,
        <<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 8192})),
    [?assertError(_,ba_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"read">>,<<"id">> => <<"short">>,<<"read">> => <<"capabilities">>,<<"metrics">> => true},
        #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,<<"log">> => <<"../settings.config">>,
          <<"offset">> => 0,<<"length">> => 10},
        #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,<<"log">> => <<"runtime.log">>,
          <<"offset">> => 0,<<"length">> => 100000}]].
