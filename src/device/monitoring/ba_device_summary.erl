%% What this Device measured during a time range, in a few kB: its own histories
%% of levels, playback, stream changes and joining, condensed where they are, so
%% that nobody has to fetch thousands of readings to look for a cause.
%% A value that was not measured is null: unknown, never zero.
-module(ba_device_summary).
-export([own/2,validate/1]).
-ifdef(TEST).
-export([levels/3,playback/3,changes/2,joining/1]).
-endif.
-define(WORST,10).
-define(MAX_BYTES,16384).
%% Readings further apart than this have a gap between them, as in the report.
-define(GAP_MS,2500).
%% Faulty playback closer than this, of any stream, is one fault.
-define(EPISODE_MS,5000).
%% A playback row covers up to a minute from the time it is listed under.
-define(ROW_MS,60000).
-define(CHANGES,[<<"runtime_stall">>,<<"switch">>,<<"promote">>,<<"promote_path">>,<<"check_stall">>,<<"retry">>,<<"resume">>,
                  <<"calibration">>,<<"calibration_correction">>,<<"calibration_volume">>,<<"volume_request">>,<<"clock_sync_failed">>]).
-define(COUNTS,[<<"missing_frames">>,<<"late">>,<<"jumps">>,<<"packets">>]).

own(From,To) ->
    Streams=events(fun ba_stream_history:page/1,fun(#{<<"at_ms">> := At}) -> At>=From-?ROW_MS end),
    Joins=events(fun(B) -> ba_join_history:page(ba_session_scope:current(),B) end,fun(_) -> true end),
    Levels=samples(From,To,{[],[],0,null}),
    Lost=[Name || {Name,true} <- [{<<"streams">>,lost(Streams)},{<<"levels">>,level_loss(Levels,From)}]],
    #{<<"now">> => current(),<<"join">> => known(Joins,fun joining/1),
      <<"playback">> => known(Streams,fun(Rows) -> playback(Rows,From,To) end),
      <<"changes">> => known(Streams,fun(Rows) -> changes(Rows,From) end),
      <<"levels">> => case Levels of {error,_} -> null;{Rows,Outputs,_,_} -> (levels(lists:reverse(Rows),From,To))#{<<"output">> => output(Outputs)} end,
      <<"older_history_lost">> => Lost}.

known({error,_},_) -> null;
known({Rows,_},F) -> F(Rows).

%% Newest first, until Wanted ends or the history does: {Rows,Rolled}.
events(Page,Wanted) -> events(Page,Wanted,ba_json:max_count(),[]).
events(Page,Wanted,Before,Acc) ->
    case Page(Before) of
        {ok,#{<<"events">> := Rows,<<"more">> := More,<<"rolled">> := Rolled}} ->
            Fit=lists:takewhile(Wanted,Rows),
            case More andalso length(Fit)=:=length(Rows) of
                true -> events(Page,Wanted,maps:get(<<"seq">>,lists:last(Rows)),[Fit|Acc]);
                %% Rolled only matters if the range reached the oldest row.
                false -> {lists:append(lists:reverse([Fit|Acc])),Rolled andalso length(Fit)=:=length(Rows)}
            end;
        Error -> Error
    end.
lost({_,Rolled}) when is_boolean(Rolled) -> Rolled;
lost(_) -> false.

%% Only the numbers asked about are kept while the pages go by.
samples(From,To,{Rows,Outputs,_,_}) ->
    case ba_audio_observer:level_history(From,To) of
        {ok,#{<<"samples">> := Page,<<"more">> := More,<<"dropped">> := Dropped,<<"oldest_ms">> := Oldest}=P} ->
            Next={lists:reverse([compact(R) || R <- Page],Rows),case maps:get(<<"outputs">>,P) of [] -> Outputs;New -> New end,Dropped,Oldest},
            case More of
                true -> samples(maps:get(<<"at_ms">>,lists:last(Page))+1,To,Next);
                false -> Next
            end;
        Error -> Error
    end.
level_loss({_,_,Dropped,Oldest},From) when Dropped>0,is_integer(Oldest) -> Oldest>From;
level_loss(_,_) -> false.

compact(#{<<"at_ms">> := At,<<"levels">> := Meters}=Row) ->
    Speaker=maps:get(<<"speaker">>,Meters,#{}),
    Peak=fun(M) -> maps:get(<<"peak_db">>,maps:get(M,Meters,#{}),null) end,
    Timing=maps:get(<<"timing">>,Row,#{}),
    Muted=maps:get(<<"muted">>,Speaker,0)=:=1,
    Values=(maps:merge(maps:get(<<"machine">>,Row,#{}),maps:get(<<"sync">>,Row,#{})))#{
        <<"speaker_peak_db">> => Peak(<<"speaker">>),<<"broadcast_peak_db">> => Peak(<<"broadcast">>),
        <<"microphone_peak_db">> => Peak(<<"microphone">>),
        <<"all_programs_peak_db">> => maps:get(<<"endpoint_peak_db">>,Speaker,null),
        <<"volume_pct">> => case Muted of true -> 0;false -> maps:get(<<"volume_pct">>,Speaker,null) end,
        <<"output_peak_db">> => case {Muted,Speaker} of
            {true,_} -> -96;
            {_,#{<<"peak_db">> := P,<<"volume_cdb">> := G}} -> max(-96,P+G/100);
            _ -> null
        end,
        <<"limiter_db">> => case Speaker of #{<<"limit_cdb">> := L} -> L/100;_ -> null end,
        <<"output_delay_ms">> => maps:get(<<"output_ms">>,Speaker,null),
        <<"delay_ms">> => maps:get(<<"delay_ms">>,Timing,null),<<"response_ms">> => maps:get(<<"response_ms">>,Timing,null)},
    {At,Values,maps:get(<<"queues">>,Row,#{})}.

%% Oldest first. Each value as [lowest, median, highest]; each queue at its longest.
levels(Rows,From,To) ->
    Values=lists:foldl(fun({_,V,_},A) ->
        maps:fold(fun(_,null,B) -> B;(K,N,B) -> maps:update_with(K,fun(L) -> [N|L] end,[N],B) end,A,V) end,#{},Rows),
    Queues=lists:foldl(fun({At,_,Q},A) -> maps:fold(fun(K,N,B) ->
        case B of #{K := #{<<"max">> := M}} when M>=N -> B;_ -> B#{K => #{<<"max">> => N,<<"at_ms">> => At}} end end,A,Q) end,#{},Rows),
    Times=[At || {At,_,_} <- Rows],
    Covered=case Times of [] -> 0;_ -> lists:sum([min(?GAP_MS,B-A) || {A,B} <- lists:zip(lists:droplast(Times),tl(Times))]) end,
    #{<<"measured_pct">> => percent(Covered,To-From),<<"values">> => maps:map(fun(_,L) -> spread(L) end,Values),
      <<"queues">> => maps:map(fun(_,#{<<"max">> := 0}) -> 0;(_,Q) -> Q end,Queues)}.

spread(L) ->
    Sorted=lists:sort(L),
    [tenth(N) || N <- [hd(Sorted),lists:nth(length(Sorted) div 2+1,Sorted),lists:last(Sorted)]].
tenth(N) when is_integer(N) -> N;
tenth(N) -> round(N*10)/10.
percent(_,0) -> null;
percent(Part,Whole) -> round(1000*Part/Whole)/10.

%% Its name can hold a person's name, so only the full history tells it.
output([]) -> null;
output(Outputs) -> maps:with([<<"kind">>,<<"enhancements">>,<<"effects">>],lists:last(Outputs)).

playback(Rows,From,To) ->
    All=lists:sort(fun(#{<<"from_ms">> := A},#{<<"from_ms">> := B}) -> A=<B end,
        [P || #{<<"action">> := <<"playback">>,<<"playback">> := #{<<"from_ms">> := A,<<"to_ms">> := B}=P} <- Rows,B>=From,A=<To]),
    Measured=[P || #{<<"status">> := Status}=P <- All,Status=/= <<"unknown">>],
    Length=fun(#{<<"from_ms">> := A,<<"to_ms">> := B}) -> max(0,min(B,To)-max(A,From)) end,
    {Covered,_}=lists:foldl(fun(#{<<"from_ms">> := A,<<"to_ms">> := B},{N,Reached}) ->
        End=min(B,To),{N+max(0,End-max(A,Reached)),max(Reached,End)} end,{0,From},Measured),
    Sum=fun(Key,L) -> case Measured of [] -> null;_ -> lists:sum([maps:get(Key,P,0) || P <- L]) end end,
    Faults=faults([P || #{<<"status">> := S}=P <- Measured,S=/= <<"continuous">>]),
    #{<<"measured_pct">> => percent(Covered,To-From),
      <<"continuous_pct_of_measured">> => percent(lists:sum([Length(P) || #{<<"status">> := <<"continuous">>}=P <- Measured]),
                                                  lists:sum([Length(P) || P <- Measured])),
      <<"missing_frames">> => Sum(<<"missing_frames">>,Measured),
      <<"missing_while_no_packets">> => Sum(<<"missing_frames">>,[P || #{<<"packets">> := 0}=P <- Measured]),
      <<"late">> => Sum(<<"late">>,Measured),<<"jumps">> => Sum(<<"jumps">>,Measured),
      <<"faults_count">> => length(Faults),
      <<"faults">> => lists:sublist(lists:sort(fun(A,B) -> maps:get(<<"missing_frames">>,A)>=maps:get(<<"missing_frames">>,B) end,Faults),?WORST)}.

faults(Rows) ->
    lists:reverse(lists:foldl(fun
        (#{<<"from_ms">> := From,<<"to_ms">> := To,<<"status">> := Status}=P,[#{<<"to_ms">> := Last,<<"what">> := What}=F|Rest])
                when From-Last=<?EPISODE_MS ->
            Counts=maps:from_list([{K,maps:get(K,F)+maps:get(K,P,0)} || K <- ?COUNTS]),
            [maps:merge(F,Counts#{<<"to_ms">> => max(Last,To),<<"what">> => lists:usort([Status|What])})|Rest];
        (#{<<"from_ms">> := From,<<"to_ms">> := To,<<"status">> := Status}=P,Done) ->
            [(maps:from_list([{K,maps:get(K,P,0)} || K <- ?COUNTS]))#{<<"from_ms">> => From,<<"to_ms">> => To,<<"what">> => [Status]}|Done]
    end,[],Rows)).

%% Newest first: calibration did something, another source or path was chosen, or a stream had to be opened again.
changes(Rows,From) ->
    Changed=fun(#{<<"action">> := <<"source_selected">>,<<"details">> := D}) -> is_map_key(<<"previous_conn">>,D);
               (#{<<"action">> := A}) -> lists:member(A,?CHANGES) end,
    Found=[maps:with([<<"at_ms">>,<<"action">>,<<"reason">>]++
                    [<<"details">> || maps:get(<<"action">>,R)=:= <<"runtime_stall">>],R) || #{<<"at_ms">> := At}=R <- Rows,At>=From,Changed(R)],
    #{<<"count">> => length(Found),<<"latest">> => lists:sublist(Found,?WORST)}.

%% The newest attempt to join, also when it began before the range.
joining([]) -> null;
joining([#{<<"attempt">> := Attempt}=Last|_]=Rows) ->
    Seen=lists:reverse(lists:takewhile(fun(#{<<"attempt">> := A}) -> A=:=Attempt end,Rows)),
    First=case lists:splitwith(fun(#{<<"count">> := N}) -> N=:=0 end,Seen) of
        {[_|_],[#{<<"elapsed_ms">> := Ms}|_]} -> Ms;
        _ -> null
    end,
    (maps:with([<<"target">>,<<"half_ms">>,<<"full_ms">>,<<"started_ms">>],Last))#{<<"first_neighbour_ms">> => First}.

current() ->
    try
        {ok,#{devices := Devices}}=ba_connection_map:local(),
        [#{<<"neighbours">> := Neighbours}=Row]=maps:values(Devices),
        #{<<"neighbours">> => length(Neighbours),<<"on_air">> => maps:get(<<"on_air">>,maps:get(<<"audio">>,Row,#{}),null),
          <<"build">> => maps:get(<<"version">>,maps:get(<<"build">>,Row,#{}),null)}
    catch _:_ -> null end.

%% The requester relies on the numbers it sorts by and on the size.
validate(#{<<"now">> := Now,<<"join">> := Join,<<"playback">> := P,<<"changes">> := C,<<"levels">> := L,<<"older_history_lost">> := Lost}=V) ->
    true=iolist_size(json:encode(V))=< ?MAX_BYTES andalso is_list(Lost),
    true=lists:all(fun(X) -> X=:=null orelse is_map(X) end,[Now,Join,P,C,L]),
    case P of
        null -> ok;
        #{<<"faults">> := Faults,<<"missing_frames">> := Missing,<<"faults_count">> := Count} ->
            true=(Missing=:=null orelse is_integer(Missing)) andalso is_integer(Count) andalso length(Faults)=< ?WORST,
            true=lists:all(fun(#{<<"from_ms">> := A,<<"to_ms">> := B,<<"missing_frames">> := N}) ->
                time(A) andalso time(B) andalso is_integer(N) end,Faults)
    end,
    case Join of null -> ok;#{<<"started_ms">> := Started} -> true=time(Started) end,
    case C of
        null -> ok;
        #{<<"count">> := All,<<"latest">> := Latest} ->
            true=is_integer(All) andalso length(Latest)=< ?WORST andalso lists:all(fun(#{<<"at_ms">> := At}) -> time(At) end,Latest)
    end,
    case L of
        null -> ok;
        #{<<"queues">> := Queues} -> true=lists:all(fun(0) -> true;(#{<<"max">> := _,<<"at_ms">> := At}) -> time(At) end,maps:values(Queues))
    end,ok.
time(Ms) -> is_integer(Ms) andalso Ms>=0 andalso Ms<253402300800000.
