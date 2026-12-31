-module(swarm_report_helpers_tests).
-include_lib("eunit/include/eunit.hrl").

id(N) -> binary:encode_hex(<<N:256>>).
devices(Count) -> [#{id => id(N),name => <<"device-",(integer_to_binary(N))/binary>>} || N <- lists:seq(1,Count)].
summary(N) ->
    Run=#{<<"action">> => <<"playback">>,<<"at_ms">> => 1000+N,<<"reason">> => <<"missing_frames">>,<<"details">> => #{<<"ssrc">> => 1},
          <<"playback">> => #{<<"from_ms">> => 1000+N,<<"to_ms">> => 2000+N,<<"status">> => <<"missing_frames">>,
                              <<"missing_frames">> => N,<<"late">> => 0,<<"jumps">> => 0,<<"packets">> => 9}},
    #{<<"now">> => null,<<"join">> => null,<<"levels">> => null,<<"older_history_lost">> => [],
      <<"playback">> => ba_device_summary:playback([Run],0,100000),<<"changes">> => null}.
number(Id) -> binary:decode_unsigned(binary:decode_hex(Id)).

%% Reads go straight to the summaries; a helper answers as help/1 does, over the wire form.
ask(Failing) ->
    Test=self(),
    fun(Id,#{<<"read">> := <<"summary">>}) -> Test!{direct,Id},{ok,summary(number(Id))};
       (Helper,#{<<"read">> := <<"help">>,<<"devices">> := Packed}) ->
            ?assert(byte_size(Packed)=<256),
            Ids=[binary:encode_hex(D) || <<D:32/binary>> <= Packed],
            case maps:get(Helper,Failing,none) of
                none ->
                    Answers=[{#{name => I,id => I},case number(I) rem 9 of 0 -> {error,timeout};_ -> {ok,summary(number(I))} end} || I <- Ids],
                    Wire=swarm_report_helpers:encode(swarm_session_report:part(Answers)),
                    {ok,swarm_report_helpers:decode(Wire)};
                Error -> Error
            end
    end.
directs() -> receive {direct,Id} -> [Id|directs()] after 0 -> [] end.
read() -> #{<<"read">> => <<"summary">>,<<"from_ms">> => 0,<<"to_ms">> => 100000}.

helpers_give_the_direct_report_and_missed_devices_are_read_directly_test() ->
    Devices=devices(50),
    {Alone,0}=swarm_report_helpers:collect(read(),Devices,[],ask(#{})),
    ?assertEqual(50,length(directs())),
    {Helped,Through}=swarm_report_helpers:collect(read(),Devices,[id(1),id(2),id(3)],ask(#{})),
    Again=directs(),
    %% Those the helpers could not read, and only those.
    ?assertEqual([9,18,27,36,45],lists:sort([number(I) || I <- Again])),
    ?assertEqual(45,Through),
    ?assertEqual(swarm_session_report:finish(Alone,50,0,100000),swarm_session_report:finish(Helped,50,0,100000)).

a_refusing_helpers_devices_are_read_directly_test() ->
    Devices=devices(20),
    {Part,Through}=swarm_report_helpers:collect(read(),Devices,[id(1),id(2)],ask(#{id(2) => {error,refused}})),
    %% Its eight (9 to 16), and the one a working helper could not read (18).
    ?assertEqual(11,Through),
    ?assertEqual(9,length(directs())),
    ?assertMatch(#{devices_answered := 20,not_answered_count := 0},swarm_session_report:finish(Part,20,0,100000)).

a_part_about_other_devices_is_not_used_test() ->
    Devices=devices(4),
    Honest=ask(#{}),
    Lying=fun(Id,#{<<"read">> := <<"summary">>}=R) -> Honest(Id,R);
             (_,_) -> {ok,swarm_session_report:part([{#{name => id(99),id => id(99)},{ok,summary(99)}}])}
          end,
    {Part,0}=swarm_report_helpers:collect(read(),Devices,[id(1)],Lying),
    ?assertEqual(4,length(directs())),
    ?assertMatch(#{devices_answered := 4},swarm_session_report:finish(Part,4,0,100000)).

job_fits_a_signed_request_and_helping_is_off_by_default_test() ->
    Job=#{<<"from_ms">> => 1,<<"to_ms">> => 2,<<"devices">> => binary:copy(<<7>>,256)},
    ?assertEqual(ok,ba_inspection:valid_read(Job#{<<"read">> => <<"help">>})),
    ?assertError(_,ba_inspection:valid_read(Job#{<<"read">> => <<"help">>,<<"devices">> := binary:copy(<<7>>,288)})),
    ?assertEqual({error,refused},swarm_report_helpers:help(Job)).
