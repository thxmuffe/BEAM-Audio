-module(swarm_spares_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P,swarm_neighbour_policy).

id(N) -> binary:encode_hex(<<N:256>>).
none(_) -> false.

state() ->
    (?P:initial(1))#{id => id(0),active := #{id(1) => true},startup := done,
                     searched := true,primary => desk,receptions := #{desk => true}}.

repair(S) ->
    {Lost,search}=?P:path_down(id(1),S),
    swarm_spares:prepare(0,?P:start(repair,0,Lost)).

control_and_replacement_test() ->
    Control=repair(state()),
    ?assertMatch({_,{lookup,desk}},?P:advance(0,fun none/1,fun none/1,Control)),
    P=id(2),
    Learned=swarm_spares:learn([P],-1,fun none/1,(state())#{spares => []}),
    ?assertEqual(maps:get(active,state()),maps:get(active,Learned)),
    {Probe,{probe,P}}=?P:advance(0,fun none/1,fun none/1,repair(Learned)),
    {Up,{introduce,repair}}=?P:path_up(P,1,swarm_spares:remove(P,Probe)),
    Live=fun(X) -> X=:=P end,
    {Asked,[P]}=?P:offer(1,Live,?P:ready(P,Up)),
    ?assertEqual([],?P:present(Live,Asked)),
    {Joined,{activate,finish}}=?P:reply(P,repair,accepted,2,Live,Asked),
    ?assertEqual([P],?P:present(Live,Joined)),
    ?assertMatch(#{spares := [],startup := #{lookups := 0}},Joined).

bounded_fallback_test() ->
    S=swarm_spares:learn([id(N) || N <- [2,3,4]],-5,fun none/1,(state())#{spares => []}),
    {First,{probe,A}}=?P:advance(0,fun none/1,fun none/1,repair(S)),
    {Second,{probe,B}}=?P:advance(1000,fun none/1,fun none/1,First),
    ?assertNotEqual(A,B),
    {Lookup,{lookup,desk}}=?P:advance(2000,fun none/1,fun none/1,Second),
    ?assertMatch(#{startup := #{until := 20000,join := repair}},Lookup),
    ?assertMatch({_,{lookup,desk}},?P:advance(0,fun(_) -> true end,fun none/1,repair(S))).

filter_and_expiry_test() ->
    Empty=(state())#{spares => []},
    S=swarm_spares:learn([id(N) || N <- [0,1,2,3,4]],-120000,fun(P) -> P=:=id(2) end,Empty),
    ?assertEqual([{id(3),0},{id(4),0}],maps:get(spares,S)),
    ?assertMatch(#{spares := [],startup := #{queue := []}},repair(S)),
    More=lists:foldl(fun(N,Acc) -> swarm_spares:learn([id(N)],-1,fun none/1,Acc) end,S,lists:seq(3,50)),
    ?assertEqual(30,length(maps:get(spares,More))),
    ?assertEqual(2,length(maps:get(queue,maps:get(startup,repair(More))))),
    ?assertEqual([],maps:get(spares,repair(Empty#{spares := [{id(3),1}],failed := #{id(3) => 5}}))).

sample_test() ->
    Ids=[id(N) || N <- lists:seq(1,10)],
    {Active,Spare}=lists:split(5,Ids),
    Sample=swarm_spares:sample(Active,Spare),
    ?assertEqual(3,length(Sample--Spare)),
    ?assertEqual(2,length(Sample--Active)),
    ?assertEqual(ok,swarm_spares:valid(Sample)),
    [?assertException(error,_,swarm_spares:valid(Bad)) || Bad <- [[],Ids,[id(1),id(1)],[<<"bad">>]]].

ranked_repair_test() ->
    [A,B,C]=[id(N) || N <- [2,3,4]],
    Role=#{<<"name">> => <<"nearby">>,<<"count">> => 1,<<"prefer">> => [<<"proximity">>]},
    Config=#{<<"roles">> => [Role],<<"proximity">> => #{A => 3,B => 1,C => 2}},
    S=state(),
    {reply,{ok,#{exchange := true}},On}=swarm_neighbourhoods:configure(Config,S),
    {reply,{error,_},On}=swarm_neighbourhoods:configure(Config#{<<"roles">> := [Role#{<<"count">> := 0}]},On),
    More=swarm_spares:learn([A,B,C],-1,fun none/1,On),
    ?assertMatch(#{startup := #{queue := [B,AorC]}} when AorC=:=A orelse AorC=:=C,repair(More)),
    {reply,{ok,_},Changed}=swarm_neighbourhoods:configure(Config#{<<"prefer">> => [A]},More),
    ?assertEqual(maps:get(spare_timer,On),maps:get(spare_timer,Changed)),
    ?assertMatch(#{startup := #{queue := [A,B]}},repair(Changed)),
    {reply,{ok,#{preferences := #{}}},Off}=swarm_neighbourhoods:configure(#{},Changed),
    ?assertEqual(swarm_settings:app(spare_exchange,false),maps:is_key(spares,Off)).

filled_roles_test() ->
    Prefs=#{roles => [#{count => 1,prefer => [capacity]},#{count => 1,prefer => [proximity]}],
            prefer => [],proximity => #{near => 0}},
    Spare=[#{peer => relay,capacity => 2},#{peer => near}],
    ?assertEqual([relay,near],swarm_tman:repair([],Spare,Prefs)),
    ?assertEqual([near,relay],swarm_tman:repair([#{peer => existing,capacity => 1}],Spare,Prefs)).

poor_evidence_does_not_exclude_test() ->
    Rows=[#{peer => a,availability => busy,availability_ms_ago => 1},
          #{peer => b,status => timeout,miss_ages_ms => [10,20]}],
    Config=#{roles => [],prefer => [a],proximity => #{}},
    ?assertEqual([a,b],swarm_tman:repair([],Rows,Config)),
    ?assertEqual([c,a,b],swarm_tman:repair([],Rows++[#{peer => c}],Config)).

ranking_evidence_test() ->
    [A,B,C]=[id(N) || N <- [2,3,4]],
    Config=#{roles => [],prefer => [],proximity => #{}},
    S=(state())#{preferences => Config},
    {[A,B,C],First}=swarm_neighbourhoods:order([A,B,C],S,[]),
    ?assertMatch(#{ranking := #{repairs := 1,candidates := 3,known := 0,
                               first_changed := 0,pair_changed := 0}},First),
    {[C,A,B],Next}=swarm_neighbourhoods:order([A,B,C],First#{preferences := Config#{prefer := [C]}},[]),
    ?assertMatch(#{ranking := #{repairs := 2,candidates := 6,known := 1,
                               first_changed := 1,pair_changed := 1}},Next),
    ?assertEqual({[A,B],state()},swarm_neighbourhoods:order([A,B],state(),[])).

recipient_specific_recommendations_test() ->
    [A,B,C,D,E,F]=[id(N) || N <- lists:seq(2,7)],
    Rows=[#{peer => A,availability => busy,availability_ms_ago => 10},
          #{peer => B,heard_ms_ago => 200},#{peer => C,availability => idle,availability_ms_ago => 10},
          #{peer => D,heard_ms_ago => 300}],
    ?assertEqual([C,B,A,E,F],swarm_recommendations:select(Rows,[E,F],[])),
    ?assertEqual([B,D,A,F,E],swarm_recommendations:select(Rows,[E,F],[C,E])),
    %% Same shuffled inputs, two recipients with different previous samples.
    S=swarm_recommendations:received(id(8),[A],0,state()),
    {[B,C,A,E,F],Sent}=swarm_recommendations:sample(id(8),[A,B,C],[E,F],1,S),
    {[A,B,C,E,F],_}=swarm_recommendations:sample(id(9),[A,B,C],[E,F],1,Sent),
    {[A,B,C,E,F],_}=swarm_recommendations:sample(id(8),[A,B,C],[E,F],60001,Sent),
    ?assertMatch(#{ranking := #{recipient_changed := 1}},Sent).

recommendation_lifetime_test() ->
    [A,B,C]=[id(N) || N <- [2,3,4]],
    {reply,{ok,_},On}=swarm_neighbourhoods:configure(#{<<"recommend">> => true},state()),
    S=swarm_spares:received(id(1),[C,A,B],0,fun none/1,On),
    Hints=swarm_recommendations:hints(1,S),
    ?assertEqual([{recommended,C}],Hints),
    {[C,A,B],Ranked}=swarm_neighbourhoods:order([A,B,C],S,Hints),
    ?assertMatch(#{ranking := #{hints := 1,pair_changed := 1}},Ranked),
    ?assertEqual([],swarm_recommendations:hints(60000,S)),
    ?assertEqual([],swarm_recommendations:hints(1,swarm_recommendations:forget(id(1),S))),
    {reply,{ok,_},Reset}=swarm_neighbourhoods:configure(#{},S),
    ?assertNot(is_map_key(exchanges,Reset)).

probe_and_admission_counts_test() ->
    P=id(2),
    S=repair(swarm_spares:learn([P],-1,fun none/1,(state())#{spares => []})),
    ?assertEqual(S,swarm_spares:admitted(P,S)),
    Sent=swarm_spares:probe(P,S),
    ?assertEqual(Sent,swarm_spares:probe(P,Sent)),
    Joined=swarm_spares:admitted(P,Sent),
    ?assertEqual(Joined,swarm_spares:admitted(P,Joined)),
    ?assertMatch(#{ranking := #{spare_probes := 1,spare_admissions := 1}},Joined).

formation_only_test() ->
    [A,B,C,D,E,F]=Peers=[id(I) || I <- lists:seq(1,6)],
    S=(?P:initial(7))#{id => id(0)},
    Control=?P:contacts(Peers,1,?P:start(join,0,S)),
    ?assertEqual(Control,swarm_neighbourhoods:formation(1,Control)),
    Input=#{<<"formation_only">> => true},
    {reply,{ok,#{exchange := false}},Unknown}=swarm_neighbourhoods:configure(Input,Control),
    Unchanged=swarm_neighbourhoods:formation(1,Unknown),
    ?assertEqual(?P:initial_groups(1,Control),?P:initial_groups(1,Unchanged)),
    Pref=Input#{<<"prefer">> => [F,E,D,C,B,A]},
    {reply,{ok,_},Configured}=swarm_neighbourhoods:configure(Pref,Control),
    Ranked=swarm_neighbourhoods:formation(1,Configured),
    ?assertEqual({[{F,2},{E,1},{D,1}],[A,B,C]},?P:initial_groups(1,Ranked)),
    ?assertMatch(#{ranking := #{known := 6,roots_changed := 1}},Ranked),
    Retry=Configured#{searched := true},
    ?assertEqual(Retry,swarm_neighbourhoods:formation(1,Retry)),
    ?assertEqual({Peers,Retry},swarm_neighbourhoods:order(Peers,Retry,[])),
    ?assertMatch({reply,{error,_},_},swarm_neighbourhoods:configure(Input#{<<"recommend">> => true},Control)).

one_nearby_root_test() ->
    [A,B,C,D,E]=Peers=[id(I) || I <- lists:seq(1,5)],
    S=(?P:initial(7))#{id => id(0)},
    Control=?P:contacts(Peers,1,?P:start(join,0,S)),
    Pref=#{<<"formation_only">> => true,
           <<"roles">> => [#{<<"name">> => <<"nearby">>,<<"count">> => 1,
                             <<"prefer">> => [<<"proximity">>]}],
           <<"proximity">> => #{A => 2,B => 2,C => 1,D => 1,E => 0}},
    {reply,{ok,_},Configured}=swarm_neighbourhoods:configure(Pref,Control),
    Ranked=swarm_neighbourhoods:formation(1,Configured),
    ?assertEqual({[{E,2},{A,1},{B,1}],[C,D]},?P:initial_groups(1,Ranked)).

observe_only_test() ->
    [Outside,Current,Alternative,Unknown]=[id(N) || N <- lists:seq(1,4)],
    S=(state())#{outside => #{peer => Outside},target := 2,
                 active := #{Outside => true,Current => true},contacts := [Alternative]},
    Bands=#{Outside => 3,Current => 2,Alternative => 1,Unknown => 0},
    Input=#{<<"observe_proximity">> => Bands},
    {reply,{ok,View},Next}=swarm_neighbourhoods:configure(Input,S),
    ?assertMatch(#{exchange := false,observation := #{candidates := 1,
                   proposal := #{from := Current,to := Alternative,old_band := 2,new_band := 1}}},View),
    #{observation := #{slots := 2,better := Better}}=View,
    ?assertEqual([Alternative,Unknown],lists:sort(Better)),
    ?assertEqual(0,?P:free_slots(Next#{startup := #{requested => #{Alternative => true,Unknown => true}}})),
    ?assertEqual(View,swarm_neighbourhoods:view(Next)),
    ?assertEqual(Next,swarm_neighbourhoods:formation(1,Next)),
    ?assertEqual({[Current,Alternative],Next},swarm_neighbourhoods:order([Current,Alternative],Next,[])),
    ?assertMatch(#{observation := #{proposal := null}},swarm_neighbourhoods:view(Next#{target := 3})),
    ?assertEqual(null,swarm_tman:propose(Bands#{Alternative := 2},[Current],[#{peer => Alternative}])),
    ?assertMatch({reply,{error,_},_},swarm_neighbourhoods:configure(Input#{<<"recommend">> => true},S)).

ranked_alternatives_test() ->
    [Current,A,B,C,D,E]=[id(N) || N <- lists:seq(1,6)],
    S=(state())#{contacts := [A,B,C,D,E]},
    Bands=#{Current => 2,A => 1,B => 0,C => 1,D => 1,E => 2},
    {reply,{ok,View},_}=swarm_neighbourhoods:configure(#{<<"observe_proximity">> => Bands},S),
    #{observation := #{choices := [First|_]=Choices,proposal := First,better := Better}}=View,
    ?assertEqual([B,A,C],[P || #{to := P} <- Choices]),
    ?assertEqual([B,A,C,D],Better).

public_labels_test() ->
    {ok,Labels}=swarm_device_api:command(sticky_labels,#{}),
    ?assertEqual(#{recommended => <<"Recommended">>,needs_attention => <<"Needs attention">>},Labels),
    ?assertError(badarg,swarm_sticky_labels:attach(busy,id(1))),
    ?assertError(badarg,swarm_sticky_labels:attach(<<"recommended">>,id(1))).
