-module(swarm_requests_tests).
-include_lib("eunit/include/eunit.hrl").

%% Only reads are addressed requests now; wishes, answers, bans and playback
%% control are gossip records (swarm_gossip topics).
only_reads_are_requests_test() ->
    [?assertError(_,swarm_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"ended">>},
        #{<<"kind">> => <<"privilege">>,<<"privilege">> => <<"on_air">>,<<"held">> => true},
        #{<<"kind">> => <<"rename_request">>,<<"name">> => <<"Living room">>},
        #{<<"kind">> => <<"unknown">>}]].

%% A read names what it reads (swarm_reads); a log read is a bounded chunk.
reads_are_capabilities_or_bounded_log_chunks_test() ->
    Id=binary:copy(<<"A">>,32),
    ?assertEqual(ok,swarm_requests:valid(#{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"capabilities">>,<<"metrics">> => true})),
    ?assertEqual(ok,swarm_requests:valid(#{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,
        <<"log">> => <<"runtime.log">>,<<"offset">> => 0,<<"length">> => 8192})),
    [?assertError(_,swarm_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"read">>,<<"id">> => <<"short">>,<<"read">> => <<"capabilities">>,<<"metrics">> => true},
        #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,<<"log">> => <<"../device.config">>,
          <<"offset">> => 0,<<"length">> => 10},
        #{<<"kind">> => <<"read">>,<<"id">> => Id,<<"read">> => <<"inspect">>,<<"log">> => <<"runtime.log">>,
          <<"offset">> => 0,<<"length">> => 100000}]].
