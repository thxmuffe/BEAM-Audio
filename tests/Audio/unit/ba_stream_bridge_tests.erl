-module(ba_stream_bridge_tests).
-include_lib("eunit/include/eunit.hrl").

-define(MAC,binary:copy(<<"A">>,64)).
-define(ME,binary:copy(<<"B">>,64)).
-define(OTHER,binary:copy(<<"C">>,64)).

copy(Session,Device,Origin,Crossings,Left) -> copy(Session,Device,Origin,Crossings,Left,undefined).
copy(Session,Device,Origin,Crossings,Left,Media) ->
    Key=case Crossings of 0 -> <<"default-output">>;_ -> name(Origin,Crossings,Left) end,
    #{session => Session,device => Device,key => Key,origin => Origin,crossings => Crossings,left => Left,
      media => Media,fresh => is_pid(Media),offer => #{name => <<"Music">>}}.
name(Origin,Crossings,Left) ->
    iolist_to_binary(["bridge:",Origin,$:,integer_to_list(Crossings),$:,integer_to_list(Left)]).
plan(Current,Copies,Bridge) -> {Skip,Carry}=ba_stream_bridge:plan(?ME,Current,Copies,Bridge),{Skip,maps:keys(Carry)}.

a_bridge_offers_a_broadcast_in_its_other_sessions_test() ->
    Copies=[copy(one,?MAC,?MAC,0,2)],
    ?assertEqual({[],[name(?MAC,1,1)]},plan(two,Copies,true)),
    ?assertEqual({[],[]},plan(one,Copies,true)),
    ?assertEqual({[],[]},plan(two,Copies,false)).

reach_ends_the_journey_test() ->
    ?assertEqual({[],[]},plan(two,[copy(one,?MAC,?MAC,0,0)],true)),
    ?assertEqual({[],[]},plan(two,[copy(one,?OTHER,?MAC,2,0)],true)).

%% A copy that is as near already needs no Bridge; equal Bridges both offer.
a_session_that_has_it_as_near_gets_no_copy_test() ->
    Direct=[copy(one,?MAC,?MAC,0,8),copy(two,?MAC,?MAC,0,8)],
    ?assertEqual({[],[]},plan(one,Direct,true)),
    ?assertMatch({[_],[]},plan(two,Direct,true)),
    Same=[copy(one,?MAC,?MAC,0,8),copy(two,?OTHER,?MAC,1,7)],
    ?assertEqual({[{?OTHER,name(?MAC,1,7)}],[name(?MAC,1,7)]},plan(two,Same,true)).

%% Nobody hears their own Broadcast back, or passes it on again.
own_broadcast_is_left_alone_test() ->
    Copies=[copy(two,?OTHER,?ME,1,7)],
    ?assertEqual({[{?OTHER,name(?ME,1,7)}],[]},plan(two,Copies,true)),
    ?assertEqual({[],[]},plan(three,Copies,true)).

%% Of equal copies the one already playing stays.
a_playing_copy_is_kept_test() ->
    Copies=[copy(one,?MAC,?MAC,0,0),copy(two,?MAC,?MAC,0,0,self())],
    ?assertMatch({[_],[]},plan(one,Copies,false)),
    ?assertEqual({[],[]},plan(two,Copies,false)).

names_test() ->
    ?assertEqual({?MAC,1,7},ba_stream_bridge:bridged(name(?MAC,1,7))),
    ?assertEqual(?MAC,ba_stream_bridge:origin(?OTHER,name(?MAC,1,7))),
    ?assertEqual(?OTHER,ba_stream_bridge:origin(?OTHER,<<"default-output">>)),
    [?assertEqual(false,ba_stream_bridge:bridged(K)) ||
        K <- [<<"default-output">>,<<"microphone">>,name(?MAC,9,0),name(?MAC,0,1),<<"bridge:short:1:1">>]],
    %% An offer and its topic name have room for it.
    ?assert(byte_size(name(?MAC,8,8))=<128).
