-module(ba_audio_endpoints_tests).
-include_lib("eunit/include/eunit.hrl").

rows() ->
    ba_audio_endpoints:rows(#{outputs => [
            #{name => <<"Klipsch">>,channels => 2,id => <<"bt">>,onboard => false,volume => 0.4,latency_ms => 151.26},
            #{name => <<"Mac">>,channels => 2,id => <<"mac">>,onboard => true,volume => -1,latency_ms => -1}],
          microphones => [#{name => <<"Mic">>,channels => 1,id => <<"m">>,volume => 0.5,latency_ms => 12}]},
        #{audio => #{speaker => #{state => running,meter => #{<<"volume_pct">> => 41,<<"peak_db">> => -20.5}}},
          history => fun(<<"bt">>) -> [#{at => 2,ms => 81.54,round => <<"R">>},#{at => 1,ms => 80.9,round => <<"Q">>}];(_) -> [] end,
          measured => [#{id => <<"bt">>,channel => 2,db => -1.5}],
          timing => #{ms => 81.543,outputs => [#{id => <<"bt">>,ms => 81.543,round => <<"R">>},#{id => <<"mac">>,ms => 0.0,round => <<"R">>}]}}).

one_form_test() ->
    #{<<"speakers">> := [L,R,Mac,_]=Speakers,<<"microphones">> := [Mic]}=rows(),
    ?assertMatch(#{<<"channel">> := <<"L">>,<<"state">> := <<"running">>,<<"volume_pct">> := 41,<<"level_db">> := -20.5,<<"delay_ms">> := 151.3,
                   <<"measured_level_db">> := null,<<"measured_offset_ms">> := 81.5,<<"applied_offset_ms">> := 81.5},L),
    ?assertMatch(#{<<"channel">> := <<"R">>,<<"measured_level_db">> := -1.5},R),
    %% Only the output that plays has an offset in force. What is not known is null.
    ?assertMatch(#{<<"in_use">> := false,<<"volume_pct">> := null,<<"level_db">> := null,<<"delay_ms">> := null,
                   <<"measured_offset_ms">> := +0.0,<<"applied_offset_ms">> := null},Mac),
    ?assertMatch(#{<<"channel">> := <<>>,<<"volume_pct">> := 50,<<"delay_ms">> := 12.0,<<"applied_offset_ms">> := null},Mic),
    [?assertEqual(maps:keys(L),maps:keys(Row)) || Row <- [Mic|Speakers]].

travels_test() ->
    Sent=swarm_cose:decode(swarm_cose:encode(#{<<"ok">> => rows()})),
    Read=#{<<"read">> => <<"endpoints">>},
    ok=ba_inspection:valid_read(Read),
    {ok,#{<<"speakers">> := [Row|_]}=V}=ba_inspection:check_reply(Read,Sent),
    [?assertException(error,_,ba_audio_endpoints:validate(V#{<<"speakers">> := Bad})) ||
        Bad <- [lists:duplicate(129,Row),[Row#{<<"volume_pct">> := <<"loud">>}],[Row#{<<"history">> := [[1,<<"x">>,<<"R">>]]}],[Row#{<<"name">> := 1}]]].

table_test() ->
    V=rows(),#{<<"microphones">> := Mics}=V,
    Table=fun(Kind) -> unicode:characters_to_list(ba_cli_endpoints:render(Kind,[
        #{<<"name">> => unicode:characters_to_binary([<<"Mac | ">>,16#201C,"Kitchen",16#201D,<<" | 1">>]),<<"id">> => <<"A">>,<<"endpoints">> => V#{<<"microphones">> := [M#{<<"name">> := <<"M\e[31m">>} || M <- Mics]},<<"error">> => null},
        #{<<"name">> => <<"iPhone | Old | 1">>,<<"id">> => <<"B">>,<<"endpoints">> => null,<<"error">> => <<"timeout">>}])) end,
    Speakers=Table(<<"speakers">>),
    [?assertNotEqual(nomatch,string:find(Speakers,Part)) || Part <- ["Speaker","Kitchen Mac.Klipsch.L  A   running","41%","2: 80.9 to 81.5 ms","81.5 ms","Kitchen Mac.Mac.R","not used","No answer from ","timeout"]],
    ?assertNotEqual(nomatch,string:find(Table(<<"microphones">>),"\nKitchen Mac  ")),
    ?assertEqual(nomatch,string:find(Table(<<"microphones">>),"\e")).

clock_table_test() ->
    Table=unicode:characters_to_list(ba_cli_endpoints:render_clocks([
        #{<<"name">> => <<"Mac | a | 1">>,<<"id">> => <<"A">>,<<"error">> => null,<<"clock">> => #{<<"state">> => <<"synchronized">>,
          <<"source">> => <<"ntp">>,<<"uncertainty_ns">> => 1234567,<<"age_ns">> => 5.0e9}},
        #{<<"name">> => <<"Mac | b | 1">>,<<"id">> => <<"B">>,<<"clock">> => null,<<"error">> => <<"timeout">>}])),
    [?assertNotEqual(nomatch,string:find(Table,Part)) || Part <- ["synchronized  ntp","1.23 ms","5 s ago","No answer from "]].

measure_only_invitation_test() ->
    {calibration,_,_,Valid}=ba_calibration_records:gossip_topic(<<"calibrate:",(binary:copy(<<"A">>,32))/binary>>),
    Members=#{<<"members">> => [binary:copy(<<"1">>,64)]},
    [?assertEqual(ok,Valid(V)) || V <- [Members,Members#{<<"apply">> => false},#{<<"apply">> => true}]],
    [?assertException(error,_,Valid(V)) || V <- [Members#{<<"apply">> => 1},#{<<"apply">> => false}]].
