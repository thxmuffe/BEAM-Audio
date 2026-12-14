-module(ba_quiescence_tests).
-include_lib("eunit/include/eunit.hrl").

%% A request with a 500-Device limit finishes at 500 reports; later Devices are ignored and the
%% asker gets its answer at once, instead of waiting for (and holding) a million.
session_wide_requests_keep_only_the_first_500_answers_test() ->
    Id= <<"REQUEST">>,Expires=erlang:system_time(millisecond)+60000,
    Self=binary:copy(<<"0">>,64),Tag=make_ref(),
    Timer=erlang:start_timer(60000,self(),idle),Max=erlang:start_timer(60000,self(),deadline),
    C=#{from => {self(),Tag},kind => <<"devices">>,limit => 500,rows => #{Self => #{id => Self,name => <<"self">>}},
        blocks => #{},timer => Timer,max => Max,idle => 2000,
        deadline => erlang:monotonic_time(millisecond)+60000,expires => Expires},
    Answer=fun(N,State) ->
        Author=binary:encode_hex(<<N:256>>),
        {noreply,Next}=ba_quiescence:handle_cast({answer,Author,Id,#{<<"name">> => <<"d">>,<<"expires_ms">> => Expires}},State),
        Next
    end,
    Final=lists:foldl(Answer,#{Id => C},lists:seq(1,2000)),
    receive {Tag,{ok,Rows}} -> ?assertEqual(500,length(Rows)) after 1000 -> error(no_reply) end,
    ?assertNot(maps:is_key(Id,Final)).

partial_reads_the_newest_running_collection_of_a_kind_test() ->
    Row=fun(Id) -> #{id => Id} end,
    Running=#{<<"a">> => #{kind => <<"monitor_graph">>,deadline => 10,rows => #{<<"x">> => Row(<<"x">>)}},
              <<"b">> => #{kind => <<"monitor_graph">>,deadline => 20,rows => #{<<"x">> => Row(<<"x">>),<<"y">> => Row(<<"y">>)}},
              <<"c">> => #{kind => <<"devices">>,deadline => 5,rows => #{<<"z">> => Row(<<"z">>)}}},
    ?assertEqual([Row(<<"x">>),Row(<<"y">>)],ba_quiescence:newest(<<"monitor_graph">>,Running)),
    ?assertEqual([Row(<<"z">>)],ba_quiescence:newest(<<"devices">>,Running)),
    ?assertEqual([],ba_quiescence:newest(<<"monitor_graph">>,#{})).
