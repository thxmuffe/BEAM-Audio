-module(ba_direct_path_tests).
-include_lib("eunit/include/eunit.hrl").

%% ICE offer and answer between two neighbours (ba_direct_path): what a setup from
%% the neighbour means for this side's path to it.
setup(U,To) -> #{<<"ufrag">> => U,<<"pwd">> => <<"p">>,<<"candidates">> => #{},<<"to">> => To}.
path(Local,Remote) ->
    maps:merge(#{agent => self(),state => checking,candidates => [],received => 0},
        maps:from_list([{local,Local} || Local=/=undefined]++[{remote,{Remote,<<"p">>}} || Remote=/=undefined])).

the_same_credentials_again_change_nothing_test() ->
    [?assertEqual(ignore,ba_direct_path:answer(Role,path(<<"mine">>,<<"theirs">>),setup(<<"theirs">>,To)))
        || Role <- [controlled,controlling],To <- [null,<<"mine">>,<<"old">>]].

the_controlled_side_follows_the_newest_offer_test() ->
    %% First offer, or a new one after the controller restarted: take it
    %% (ex_ice restarts this agent if it had other credentials).
    ?assertEqual(take,ba_direct_path:answer(controlled,path(<<"mine">>,undefined),setup(<<"offer">>,null))),
    ?assertEqual(take,ba_direct_path:answer(controlled,path(<<"mine">>,<<"offer">>),setup(<<"new offer">>,null))),
    ?assertEqual(take,ba_direct_path:answer(controlled,path(undefined,undefined),setup(<<"offer">>,null))).

the_controller_takes_only_answers_to_its_current_agent_test() ->
    ?assertEqual(take,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"mine">>))),
    %% An answer to an older agent, or one sent before the offer arrived.
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,<<"old">>))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"answer">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(undefined,undefined),setup(<<"answer">>,null))).

new_credentials_answering_the_current_agent_mean_a_restart_test() ->
    %% The other side restarted after it answered: offer again, once. Its
    %% answer then reaches an agent without remote credentials and is taken.
    ?assertEqual(restart,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"restarted">>,<<"mine">>))),
    ?assertEqual(take,ba_direct_path:answer(controlling,path(<<"new">>,undefined),setup(<<"next">>,<<"new">>))).

%% The controlled side's network changed and it started over: new credentials
%% that answer nothing. A controller that had its answer offers again, once;
%% before it had any answer, such a setup is still not an answer.
a_controlled_side_that_starts_over_gets_a_new_offer_test() ->
    ?assertEqual(restart,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"fresh">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,<<"answer">>),setup(<<"answer">>,null))),
    ?assertEqual(ignore,ba_direct_path:answer(controlling,path(<<"mine">>,undefined),setup(<<"fresh">>,null))).


an_inbound_only_path_survives_an_unrelated_fanout_update_test() ->
    Peer= <<"inbound">>,
    S=#{neighbours => [],failed => [],paths => #{Peer => path(undefined,undefined)}},
    ?assertEqual({noreply,S},ba_direct_path:handle_cast({neighbours,[]},S)).
