-module(ba_reads_deadline_tests).
-include_lib("eunit/include/eunit.hrl").

expired_read_is_rejected_before_it_is_sent_test() ->
    S=#{waiting => #{}},
    Deadline=erlang:monotonic_time(millisecond)-1,
    ?assertEqual({reply,{error,timeout},S},
        ba_reads:handle_call({read,<<"peer">>,#{},Deadline},undefined,S)).

late_answer_cannot_complete_a_read_test() ->
    Ref=make_ref(),
    Id= <<"request">>,Peer= <<"peer">>,
    S=#{waiting => #{Id => #{from => {self(),Ref},peer => Peer,blocks => #{},
        deadline => erlang:monotonic_time(millisecond)-1}}},
    ?assertEqual({noreply,#{waiting => #{}}},
        ba_reads:handle_cast({block,Peer,Id,0,#{<<"data">> => <<>>,<<"more">> => false}},S)),
    receive {Ref,{error,timeout}} -> ok after 1000 -> error(no_timeout_reply) end.
