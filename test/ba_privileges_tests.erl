-module(ba_privileges_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P,ba_privileges).

%% Privileges are what each Device promises it holds (PLAN 4d); they are read
%% from gossip, as ba_gossip keeps them: {{Author,Author,Topic},Record}.
with_promises(Promises,F) ->
    Table=ets:new(ba_gossip,[named_table,public,set]),
    [true=ets:insert(Table,{{D,D,<<"privileges">>},#{author => D,subject => D,topic => <<"privileges">>,
        revision => 1,value => #{<<"held">> => Held}}}) || {D,Held} <- Promises],
    try F() after ets:delete(Table) end.

creator_starts_with_grant_on_air_and_ban_test() ->
    ?assertEqual([<<"ban">>,<<"grant">>,<<"on_air">>],?P:names(?P:creator())).

%% This Device's own saved kick_everyone (before 2026-12-02) is now ban.
saved_kick_everyone_becomes_ban_test() ->
    ?assertEqual([<<"ban">>,<<"grant">>],?P:saved([<<"kick_everyone">>,<<"grant">>,<<"unknown">>])).

promised_privileges_are_read_from_gossip_test() ->
    A=binary:copy(<<"A">>,64),B=binary:copy(<<"B">>,64),
    with_promises([{A,?P:creator()},{B,[?P:wire(on_air)]}],fun() ->
        ?assertEqual([?P:wire(on_air)],?P:promised(B)),
        ?assertEqual([],?P:promised(binary:copy(<<"C">>,64))),
        ?assertEqual([A],?P:holders(grant)),
        ?assertEqual(lists:sort([A,B]),lists:sort(?P:holders(on_air)))
    end).

only_known_privileges_are_valid_test() ->
    ?assert(?P:valid([])),
    ?assert(?P:valid(?P:creator())),
    ?assertNot(?P:valid([?P:wire(on_air),?P:wire(grant)])),  % not sorted
    ?assertNot(?P:valid([<<"stream_subscribe">>])),
    ?assertNot(?P:valid(<<"grant">>)).

microphone_contribution_needs_no_privilege_test() ->
    ?assert(?P:may_publish([],<<"microphone">>)),
    ?assertNot(?P:may_publish([],<<"default-output">>)),
    ?assertNot(?P:may_publish([?P:wire(grant)],<<"default-output">>)),
    ?assert(?P:may_publish([?P:wire(on_air)],<<"default-output">>)).

names_never_accept_retired_spellings_test() ->
    ?assertEqual(<<"grant">>,?P:parse(<<"grant">>)),
    ?assertEqual(<<"on_air">>,?P:parse(<<"on_air">>)),
    ?assertEqual(<<"ban">>,?P:parse(<<"ban">>)),
    ?assertEqual(<<"ban">>,?P:wire(ban)),
    ?assertError(_,?P:parse(<<"kick_everyone">>)),
    ?assertError(_,?P:parse(<<"owner">>)),?assertError(_,?P:parse(<<"end_session">>)),?assertError(_,?P:parse(<<"chef">>)).
