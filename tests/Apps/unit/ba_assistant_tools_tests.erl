%% The Device's own check on the assistant's tool calls: reads run in any
%% turn, actions only in the owner's; unknown commands and parameters never run.
-module(ba_assistant_tools_tests).
-include_lib("eunit/include/eunit.hrl").

call(Method,Params,Owner) ->
    #{<<"name">> => <<"device">>,<<"arguments">> => #{<<"method">> => Method,<<"params">> => Params},<<"owner">> => Owner}.

refused_test() ->
    Ban=call(<<"ban_device">>,#{<<"device">> => binary:copy(<<"A">>,64),<<"banned">> => true},false),
    ?assertEqual({error,<<"owner_only">>},ba_assistant_tools:run(Ban)),
    ?assertEqual({error,<<"owner_only">>},ba_assistant_tools:run(call(<<"send">>,#{<<"text">> => <<"hi">>},false))),
    ?assertEqual({error,<<"unknown_command">>},ba_assistant_tools:run(call(<<"invitation">>,#{},true))),
    ?assertEqual({error,<<"unknown_command">>},ba_assistant_tools:run(call(<<"assistant_tool">>,#{},true))),
    ?assertEqual({error,<<"unknown_params: method">>},ba_assistant_tools:run(call(<<"snapshot">>,#{<<"method">> => <<"leave_session">>},true))),
    ?assertEqual({error,<<"missing_params: banned">>},
                 ba_assistant_tools:run(call(<<"ban_device">>,#{<<"device">> => <<"x">>},true))),
    ?assertEqual({error,<<"params_must_be_an_object">>},ba_assistant_tools:run(call(<<"snapshot">>,[],true))),
    ?assertEqual({error,<<"invalid_tool_call">>},ba_assistant_tools:run(#{<<"name">> => <<"device">>})).

%% Owner tools include inspection and mutation.
index_test() ->
    Methods=[M || {M,_,_,_} <- ba_assistant_tools:index()],
    ?assertEqual([],Methods--device_api:methods(owner)),
    [?assert(lists:member(M,Methods)) || M <- [<<"manual">>,<<"audio_streams">>,<<"config">>,<<"output_correction">>]],
    ?assertEqual(length(Methods),length(lists:usort(Methods))),
    #{<<"instructions">> := I,<<"tools">> := [_,_]}=ba_assistant_tools:spec(),
    ?assertNotEqual(nomatch,binary:match(I,<<"value one of always, ask, no">>)),
    [?assertNotEqual(nomatch,binary:match(I,<<"- ",M/binary," (">>)) || M <- Methods].

measurement_changes_require_owner_test() ->
    [?assertEqual({error,<<"owner_only">>},
                  ba_assistant_tools:run(call(<<"measurements">>,#{<<"action">> => A},false)))
     || A <- [<<"start">>,<<"stop">>]],
    ?assertEqual({error,<<"owner_only">>},
                 ba_assistant_tools:run(call(<<"inspect">>,#{<<"log">> => <<"runtime.log">>},false))).

log_summary_test() -> log_summary(<<"ba_media_session">>),log_summary(<<"swarm_reads">>).
log_summary(Module) ->
    File= <<Module/binary,".erl:41">>,
    Params=#{<<"device">> => <<"phone">>,<<"log">> => <<"runtime.log">>},
    Read=fun
        (#{<<"offset">> := 808,<<"length">> := 8192,<<"version">> := <<"v">>}) ->
            {ok,#{<<"data">> => base64:encode(<<Module/binary," badmatch SECRET ",File/binary>>)}};
        (P) when P=:=Params -> {ok,#{<<"eof">> => false,<<"size">> => 9000,<<"version">> => <<"v">>}}
    end,
    Expected=#{<<"reason">> => <<"badmatch">>,<<"module">> => Module,
               <<"frames">> => [File]},
    ?assertEqual({ok,#{<<"errors">> => [Expected]}},swarm_assistant_log:read(Params,Read)),
    ?assertEqual({error,<<"refused">>},swarm_assistant_log:read(Params,fun(_) -> {error,<<"refused">>} end)),
    ?assertEqual({error,<<"unsupported_log">>},swarm_assistant_log:read(Params#{<<"log">> := <<"other">>},Read)).

manual_test() ->
    {ok,#{entries := Entries}}=ba_manual:search(#{<<"query">> => <<"swarm_reception_connection:resolve_ice/1">>}),
    ?assert(lists:any(fun(E) -> binary:match(E,<<"swarm_reception_connection.erl">>)=/=nomatch end,Entries)),
    ?assertEqual({error,invalid_request},ba_manual:search(#{<<"query">> => <<" ">>})).

turn_log_test() ->
    Read=fun(_) -> {ok,#{<<"data">> => base64:encode(<<"invalid_turn_server SECRET invalid_turn_server">>)}} end,
    ?assertEqual({ok,#{<<"errors">> => [#{<<"reason">> => <<"invalid_turn_server">>,<<"count">> => 2}]}},
                 swarm_assistant_log:read(#{<<"log">> => <<"runtime.log">>},Read)).
