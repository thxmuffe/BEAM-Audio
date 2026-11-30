-module(ba_requests_tests).
-include_lib("eunit/include/eunit.hrl").

%% A request record carries exactly the fields of its kind (ba_requests:valid/1,
%% also the record's own check). Privileges are conventions the sender keeps
%% (PLAN 4d): no request is refused for the sender's rights.
requests_have_exact_fields_test() ->
    [?assertEqual(ok,ba_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"ended">>},
        #{<<"kind">> => <<"privilege">>,<<"privilege">> => <<"on_air">>,<<"held">> => true},
        #{<<"kind">> => <<"rename_request">>,<<"name">> => <<"Living room">>},
        #{<<"kind">> => <<"response_request">>,<<"selection">> => <<"automatic">>},
        #{<<"kind">> => <<"response_request">>,<<"response_ms">> => 250}]],
    [?assertError(_,ba_requests:valid(P)) || P <- [
        #{<<"kind">> => <<"ended">>,<<"extra">> => 1},
        #{<<"kind">> => <<"privilege">>,<<"privilege">> => <<"owner">>,<<"held">> => true},
        #{<<"kind">> => <<"rename_request">>,<<"name">> => <<>>},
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
